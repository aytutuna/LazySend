using LazySend.Core;
using uniffi.lazy_link_ffi;
using LinkException = LazySend.Core.LinkException;

namespace LazySend.RustCore;

/// <summary>
/// This computer as a guest of other computers, over the Rust core. What the core does not keep stays in the app's own files:
/// hosts.json (with the secrets protected for this Windows user), pending.json and, apart from the core's, the gallery ids of
/// guest-index. A host that does not answer is tried again quietly, a little later each time; one that no longer
/// knows this computer is dropped.
/// </summary>
public sealed class RustGuestLink : IDisposable
{
    private static readonly TimeSpan LastRetry = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan GalleryHold = TimeSpan.FromSeconds(12);

    private readonly HostStore _hosts;
    private readonly PendingSends _pending;
    private readonly ReceivedHistory _history;
    private readonly Func<IReadOnlyList<ReceivedItem>> _known;
    private readonly Func<string> _receiveRoot;
    private readonly string _indexDirectory;
    private readonly string _guestId;
    private readonly string _guestName;
    private readonly string _appVersion;
    private readonly WindowsPlatform _platform = new();
    private readonly object _gate = new();
    private readonly Dictionary<string, CancellationTokenSource> _watching = [];
    private readonly HashSet<string> _reachable = [];
    private readonly Dictionary<string, DateTime> _galleryAt = [];
    private readonly CancellationTokenSource _stop = new();
    private bool _started;
    private bool _disposed;

    /// <summary>How long a host that does not answer is left alone the first time; it doubles up to a minute.</summary>
    internal TimeSpan FirstRetry { get; set; } = TimeSpan.FromSeconds(5);

    /// <param name="history">What this computer received from hosts, kept apart from the host's own history.</param>
    /// <param name="known">Every text and link received so far, to notice one that arrives twice.</param>
    public RustGuestLink(HostStore hosts, PendingSends pending, ReceivedHistory history, Func<IReadOnlyList<ReceivedItem>> known, Func<string> receiveRoot,
                         string indexDirectory, string guestId, string guestName, string appVersion)
    {
        _hosts = hosts;
        _pending = pending;
        _history = history;
        _known = known;
        _receiveRoot = receiveRoot;
        _indexDirectory = indexDirectory;
        _guestId = guestId;
        _guestName = guestName;
        _appVersion = appVersion;
        hosts.Changed += (_, _) => HostsChanged?.Invoke(this, EventArgs.Empty);
        hosts.Removed += (_, id) =>
        {
            StopWatching(id);
            pending.RemoveHost(id);
            try
            {
                File.Delete(Path.Combine(indexDirectory, id + ".txt"));
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // The ids stay; a gallery sync from this computer again skips what it sent before.
            }
        };
    }

    public IReadOnlyList<GuestHost> Hosts => _hosts.Hosts;
    public GuestHost? FindHost(string id) => _hosts.Find(id);
    public Func<string, CancellationToken, Task<NearbyHost?>>? Announced { private get; set; }

    public event EventHandler? HostsChanged;
    public event EventHandler<ReceivedItem>? TextReceived;
    public event EventHandler<ReceivedFile>? FileReceived;
    public event EventHandler<string>? Failed;
    public event EventHandler<string>? Forgotten;
    public event EventHandler<(string HostId, bool Reachable)>? ReachabilityChanged;
    public event EventHandler<ResumedSend>? SendResumed;

    public bool PendingListDamaged => _pending.Damaged;
    public IReadOnlyList<string> WaitingPaths => [.. _pending.Sends.Select(s => s.Path)];

    public bool IsReachable(string hostId)
    {
        lock (_gate) return _reachable.Contains(hostId);
    }

    /// <summary>The core says nothing about a file still coming in, so a gallery counts as receiving for a little after its last file.</summary>
    public bool IsReceivingGallery(string hostId)
    {
        lock (_gate) return _galleryAt.TryGetValue(hostId, out var at) && DateTime.UtcNow - at < GalleryHold;
    }

    public void Start()
    {
        lock (_gate) _started = true;
        foreach (var host in _hosts.Hosts) Watch(host.Id);
        foreach (var send in _pending.Sends)
        {
            if (_hosts.Find(send.HostId) is null) _pending.Remove(send.SendId);
            else SendResumed?.Invoke(this, new ResumedSend(send, cancellation => WaitForHostAsync(send.HostId, cancellation), (progress, cancellation) => ResumeAsync(send, progress, cancellation), () => _pending.Remove(send.SendId)));
        }
    }

    // ---- pairing

    public Task<GuestHost> PairWithLinkAsync(PairingUri link, Action<string> showMatch, CancellationToken cancellation) =>
        PairAsync(link.DesktopId, link.Name, link.Addresses, cancellation, async info =>
        {
            showMatch(SpkiFingerprint.CheckCode(link.FingerprintBytes ?? []));
            return await LazyLinkFfiMethods.SendPairWithLink(info, link.Format()).ConfigureAwait(false);
        });

    public Task<GuestHost> PairWithCodeAsync(NearbyHost host, string code, Func<string, Task<bool>> confirm, CancellationToken cancellation)
    {
        string canonical = ShortCode.Normalize(code)
                           ?? throw new LinkException(403, ErrorCode.TokenInvalid, "A code is 8 letters and digits, like 7KQ2-M9XD.");
        return PairAsync(host.Id, host.Name, host.Addresses, cancellation, async info =>
        {
            var record = await LazyLinkFfiMethods.SendPairWithCode(info, [.. host.Addresses], (ushort)host.Port, canonical, new MatchAsk(confirm)).ConfigureAwait(false);
            return record ?? throw new LinkException(403, ErrorCode.Declined, "Cancelled: the digits did not match, so nothing was sent.");
        });
    }

    private sealed class MatchAsk(Func<string, Task<bool>> ask) : SendMatchConfirm
    {
        public Task<bool> Confirm(string matchCode) => ask(matchCode.Replace(" ", ""));
    }

    private async Task<GuestHost> PairAsync(string hostId, string fallbackName, IReadOnlyList<string> addresses, CancellationToken cancellation,
                                            Func<SendGuestInfo, Task<SendHostRecord>> pair)
    {
        var info = new SendGuestInfo(_guestId, DeviceText.CleanName(_guestName), "windows", _appVersion);
        // The host replaces the secret as it answers; a watcher still polling with the old one would be refused and take the host off the list.
        StopWatching(hostId);
        try
        {
            SendHostRecord record;
            try
            {
                record = await Abandonable(Task.Run(() => pair(info)), cancellation).ConfigureAwait(false);
            }
            catch (SendFailure e)
            {
                throw Failures.ToException(e);
            }
            return await KeepAsync(record, hostId, fallbackName, addresses).ConfigureAwait(false);
        }
        finally
        {
            if (_hosts.Find(hostId) is not null) Watch(hostId);
        }
    }

    private async Task<GuestHost> KeepAsync(SendHostRecord record, string hostId, string fallbackName, IReadOnlyList<string> addresses)
    {
        if (record.Id != hostId)
        {
            await ForgetAtAsync(record).ConfigureAwait(false);
            throw new LinkException(502, "badResponse", "Another computer answered than the one chosen.");
        }
        string name = DeviceText.CleanName(record.Name);
        var host = new GuestHost
        {
            Id = record.Id,
            Name = name.Length > 0 ? name : fallbackName,
            Fingerprint = SpkiFingerprint.Text(record.Fingerprint),
            Addresses = HostStore.MergeAddresses(record.Addresses, addresses),
            Port = record.Port,
            LastAddress = record.LastAddress,
            Paired = DateTimeOffset.UtcNow,
        };
        try
        {
            _hosts.Add(host, record.Secret);
        }
        catch (Exception e) when (e is IOException or InvalidOperationException or UnauthorizedAccessException or System.Security.Cryptography.CryptographicException)
        {
            await ForgetAtAsync(record).ConfigureAwait(false);
            throw;
        }
        return host;
    }

    /// <summary>Waits for <paramref name="task"/> until <paramref name="cancellation"/>; a pairing that finishes after that is taken back, so the host does not keep a computer this one never kept.</summary>
    private async Task<SendHostRecord> Abandonable(Task<SendHostRecord> task, CancellationToken cancellation)
    {
        if (!cancellation.CanBeCanceled) return await task.ConfigureAwait(false);
        var cancelled = new TaskCompletionSource();
        using (cancellation.Register(() => cancelled.TrySetResult()))
        {
            if (await Task.WhenAny(task, cancelled.Task).ConfigureAwait(false) == task) return await task.ConfigureAwait(false);
        }
        _ = task.ContinueWith(late => ForgetAtAsync(late.Result), TaskContinuationOptions.OnlyOnRanToCompletion);
        throw new OperationCanceledException(cancellation);
    }

    /// <summary>The host counts this computer as paired when it is not kept here, so say otherwise there.</summary>
    private async Task ForgetAtAsync(SendHostRecord record)
    {
        try
        {
            await Task.Run(() => LazyLinkFfiMethods.SendForget(record, _guestId)).ConfigureAwait(false);
        }
        catch (SendFailure e)
        {
            System.Diagnostics.Trace.TraceWarning($"Could not undo a pairing that was not kept: {e.Message}");
        }
    }

    public async Task ForgetAsync(string hostId)
    {
        try
        {
            if (Record(hostId) is { } record)
            {
                var forget = Task.Run(() => LazyLinkFfiMethods.SendForget(record, _guestId));
                if (await Task.WhenAny(forget, Task.Delay(TimeSpan.FromSeconds(4))).ConfigureAwait(false) == forget) await forget.ConfigureAwait(false);
            }
        }
        catch (Exception e) when (e is SendFailure or LinkException)
        {
            // Out of reach: the host keeps its entry until its user removes it.
        }
        _hosts.Remove(hostId);
    }

    // ---- sending

    /// <summary>The same <paramref name="sendId"/> sent again is stored once by the computer.</summary>
    public Task SendTextAsync(string hostId, string text, CancellationToken cancellation, bool clip = false, string? sendId = null) =>
        SendAsync(hostId, cancellation, (session, _) => session.SendTextAs(text, clip, sendId ?? Protocol.NewSendId()));

    public Task SendLinkAsync(string hostId, string url, CancellationToken cancellation, bool clip = false, string? sendId = null) =>
        SendAsync(hostId, cancellation, (session, _) => session.SendLinkAs(url, clip, sendId ?? Protocol.NewSendId()));

    public async Task SendFileAsync(string hostId, string path, IProgress<long>? progress, CancellationToken cancellation, bool clip = false)
    {
        // What the file is when the send starts, so a run after a restart can tell that it changed.
        var info = new FileInfo(path);
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        var send = new PendingSend(hostId, Protocol.NewSendId(), Path.GetFullPath(path), stream.Length, info.LastWriteTimeUtc,
                                   Convert.ToHexStringLower(System.Security.Cryptography.SHA256.HashData(stream)));
        await SendPendingAsync(send, progress, cancellation, clip).ConfigureAwait(false);
    }

    private async Task WaitForHostAsync(string hostId, CancellationToken cancellation)
    {
        while (!IsReachable(hostId))
        {
            if (_hosts.Find(hostId) is null) throw new IOException("The computer was removed.");
            await Task.Delay(TimeSpan.FromSeconds(1), cancellation).ConfigureAwait(false);
        }
    }

    /// <summary>Carries on with a file the host may already have part of, once the host answers. Throws when the file is gone or changed.</summary>
    private async Task ResumeAsync(PendingSend send, IProgress<long>? progress, CancellationToken cancellation)
    {
        var info = new FileInfo(send.Path);
        if (!info.Exists || info.Length != send.Size || new DateTimeOffset(info.LastWriteTimeUtc) != send.Modified)
        {
            _pending.Remove(send.SendId);
            throw new IOException($"{info.Name} is gone or has changed since it was left unfinished.");
        }
        await SendPendingAsync(send, progress, cancellation, clip: false).ConfigureAwait(false);
    }

    // The entry stays only when the app is ending, so the next run carries on; a finished, failed or cancelled send leaves no entry.
    private async Task SendPendingAsync(PendingSend send, IProgress<long>? progress, CancellationToken cancellation, bool clip)
    {
        _pending.Add(send);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellation, _stop.Token);
        try
        {
            var options = new SendFileOptions(null, send.Modified.ToUnixTimeMilliseconds(), send.SendId, clip, null);
            await SendAsync(send.HostId, linked.Token, (session, _) => session.SendFile(send.Path, options, progress is null ? null : new Report(progress)))
                .ConfigureAwait(false);
        }
        catch when (_stop.IsCancellationRequested && !cancellation.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            _pending.Remove(send.SendId);
            throw;
        }
        _pending.Remove(send.SendId);
    }

    private sealed class Report(IProgress<long> progress) : SendProgress
    {
        public void Progress(ulong bytes) => progress.Report((long)bytes);
    }

    /// <summary>One session for one send: it reconnects by itself, and cancelling the token cuts it off where it stands.</summary>
    private async Task SendAsync(string hostId, CancellationToken cancellation, Func<SendSession, CancellationToken, Task> send)
    {
        using var session = SessionFor(hostId);
        using var cut = cancellation.Register(session.Cancel);
        try
        {
            await Task.Run(() => send(session, cancellation), CancellationToken.None).ConfigureAwait(false);
        }
        catch (SendFailure e) when (Failures.IsCancelled(e) || cancellation.IsCancellationRequested)
        {
            throw new OperationCanceledException(cancellation);
        }
        catch (SendFailure e)
        {
            throw Failures.ToException(e);
        }
        finally
        {
            try
            {
                Remember(hostId, await Task.Run(() => session.Host()).ConfigureAwait(false));
            }
            catch (SendFailure)
            {
                // What the session learned is only a convenience.
            }
        }
    }

    private SendSession SessionFor(string hostId) =>
        new(Record(hostId) ?? throw new LinkException(401, ErrorCode.Unauthorized, "This computer is not paired any more."), _guestId);

    /// <summary>The host as the core wants it; null when it is not kept here. Throws status 0 when its key cannot be read on this account.</summary>
    private SendHostRecord? Record(string hostId)
    {
        if (_hosts.Find(hostId) is not { } host) return null;
        if (_hosts.Secret(hostId) is not { } secret || Protocol.DecodeBase64Url(host.Fingerprint) is not { Length: SpkiFingerprint.ByteCount } pin)
        {
            throw new LinkException(0, "keyUnreadable", $"The key for {host.Name} cannot be read on this Windows account. Connect to it again.");
        }
        return new SendHostRecord(host.Id, host.Name, pin, [.. host.Addresses], (ushort)host.Port, host.LastAddress, secret);
    }

    /// <summary>Keeps what the core learned of the host (its addresses, the one that answered, its name) when it changed.</summary>
    private void Remember(string hostId, SendHostRecord learned)
    {
        if (_hosts.Find(hostId) is not { } host) return;
        string name = DeviceText.CleanName(learned.Name);
        var merged = HostStore.MergeAddresses(learned.Addresses, host.Addresses);
        if (host.LastAddress == learned.LastAddress && host.Port == learned.Port && merged.SequenceEqual(host.Addresses) && (name.Length == 0 || name == host.Name)) return;
        _hosts.Update(hostId, h =>
        {
            h.LastAddress = learned.LastAddress;
            h.Port = learned.Port;
            h.Addresses = merged;
            if (name.Length > 0) h.Name = name;
        });
    }

    // ---- taking what the hosts queue

    private void Watch(string hostId)
    {
        CancellationTokenSource watch;
        lock (_gate)
        {
            if (_disposed || !_started || _watching.ContainsKey(hostId)) return;
            watch = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            _watching[hostId] = watch;
        }
        _ = Task.Run(() => WatchAsync(hostId, watch));
    }

    private void StopWatching(string hostId)
    {
        lock (_gate)
        {
            if (_watching.Remove(hostId, out var watch)) watch.Cancel();
            _reachable.Remove(hostId);
        }
    }

    /// <summary>Keeps taking what the host queues. Whatever goes wrong, it tries again later; only a removed host or the end of the app stops it.</summary>
    private async Task WatchAsync(string hostId, CancellationTokenSource watch)
    {
        var cancellation = watch.Token;
        var retry = FirstRetry;
        string? secret = null;
        bool diskReported = false, folderReported = false;
        try
        {
            while (!cancellation.IsCancellationRequested)
            {
                try
                {
                    secret = _hosts.Secret(hostId);
                    string root = _receiveRoot();
                    using var collector = CollectorFor(hostId, root);
                    var sink = new Sink(this, hostId);
                    // The first ask comes back at once, which is how a host that answers is told from one that does not.
                    bool more = await Collect(collector, 0, sink, cancellation).ConfigureAwait(false);
                    SetReachable(hostId, true);
                    retry = FirstRetry;
                    diskReported = folderReported = false;
                    while (_receiveRoot() == root) more = await Collect(collector, more ? 0UL : (ulong)Protocol.MaxOutboxWaitSeconds, sink, cancellation).ConfigureAwait(false);
                    continue;
                }
                catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
                {
                    return;
                }
                catch (Exception e) when (e is LinkException { Status: 401 } && _hosts.Secret(hostId) == secret)
                {
                    if (Drop(hostId)) return;
                }
                catch (SendFailure.Refused e) when (e.status == 401 && _hosts.Secret(hostId) == secret)
                {
                    if (Drop(hostId)) return;
                }
                catch (SendFailure.DiskFull)
                {
                    SetReachable(hostId, true);
                    if (!diskReported) Failed?.Invoke(this, "This PC is out of disk space. Files stay queued on the other computer until there is room.");
                    diskReported = true;
                }
                catch (SendFailure.FolderUnusable e)
                {
                    SetReachable(hostId, true);
                    if (!folderReported) Failed?.Invoke(this, $"Files cannot be saved in the receive folder ({e.reason}). They stay queued on the other computer until it works.");
                    folderReported = true;
                }
                catch (SendFailure.Network)
                {
                    SetReachable(hostId, false);
                    if (await Moved(hostId, cancellation).ConfigureAwait(false)) continue;
                }
                catch (Exception)
                {
                    SetReachable(hostId, false);
                }
                try
                {
                    await Task.Delay(retry, cancellation).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    return;
                }
                retry = TimeSpan.FromTicks(Math.Min(retry.Ticks * 2, LastRetry.Ticks));
            }
        }
        finally
        {
            lock (_gate)
            {
                if (_watching.TryGetValue(hostId, out var current) && ReferenceEquals(current, watch)) _watching.Remove(hostId);
                watch.Dispose();
            }
        }
    }

    private async Task<bool> Collect(SendCollector collector, ulong wait, Sink sink, CancellationToken cancellation)
    {
        var call = Task.Run(() => collector.Collect(wait, sink));
        var cancelled = new TaskCompletionSource();
        using var registration = cancellation.Register(() => cancelled.TrySetResult());
        if (await Task.WhenAny(call, cancelled.Task).ConfigureAwait(false) != call)
        {
            // Cut where it stands: an item not yet acknowledged stays queued on the host, and every one taken before has been heard.
            collector.Cancel();
            _ = call.ContinueWith(late => late.Exception, TaskContinuationOptions.OnlyOnFaulted);
            throw new OperationCanceledException(cancellation);
        }
        bool more = await call.ConfigureAwait(false);
        Remember(sink.HostId, await Task.Run(() => collector.Host()).ConfigureAwait(false));
        return more;
    }

    /// <summary>No kept address answered: the host may have moved. The address it announces now replaces the kept ones; true when that is something new to try.</summary>
    private async Task<bool> Moved(string hostId, CancellationToken cancellation)
    {
        if (Announced is not { } announced || _hosts.Find(hostId) is not { } host) return false;
        try
        {
            if (await announced(hostId, cancellation).ConfigureAwait(false) is not { } nearby) return false;
            var merged = HostStore.MergeAddresses(nearby.Addresses, host.Addresses);
            if (nearby.Port == host.Port && merged.SequenceEqual(host.Addresses)) return false;
            _hosts.Update(hostId, h =>
            {
                h.Port = nearby.Port;
                h.Addresses = merged;
                h.LastAddress = null;
            });
            return true;
        }
        catch (Exception e) when (e is IOException or OperationCanceledException or InvalidOperationException)
        {
            return false;
        }
    }

    private bool Drop(string hostId)
    {
        string? name = _hosts.Find(hostId)?.Name;
        SetReachable(hostId, false);
        try
        {
            if (_hosts.Remove(hostId) && name is not null) Forgotten?.Invoke(this, name);
            return true;
        }
        catch (IOException)
        {
            // The entry could not be saved away; it stays and is asked again later.
            return false;
        }
    }

    private SendCollector CollectorFor(string hostId, string root)
    {
        var record = Record(hostId) ?? throw new LinkException(401, ErrorCode.Unauthorized, "This computer is not paired any more.");
        return new SendCollector(record, _guestId, root, _indexDirectory, _platform);
    }

    private void SetReachable(string hostId, bool reachable)
    {
        lock (_gate)
        {
            if (!_watching.ContainsKey(hostId) || (reachable ? !_reachable.Add(hostId) : !_reachable.Remove(hostId))) return;
        }
        ReachabilityChanged?.Invoke(this, (hostId, reachable));
    }

    /// <summary>Hears each item as the core takes it, and turns it into what the app listens for.</summary>
    private sealed class Sink(RustGuestLink link, string hostId) : SendCollectSink
    {
        public string HostId => hostId;

        public void Item(SendCollectedItem item)
        {
            if (link._hosts.Find(hostId) is not { } host) return;
            switch (item.Kind)
            {
                case ItemKind.Text or ItemKind.Link:
                    if (link._known().Any(i => i.Id == item.Id)) return;
                    bool isLink = item.Kind == ItemKind.Link;
                    var sender = new PairedDevice { Id = host.Id, Name = host.Name };
                    var stored = link._history.Add(sender, item.Kind, isLink ? null : item.Text, isLink ? item.Url : null, DateTimeOffset.UtcNow, item.Id, clip: item.Clip);
                    link.TextReceived?.Invoke(link, stored);
                    break;
                case ItemKind.File when item.Path is not null:
                    if (item.SourceId is not null)
                    {
                        lock (link._gate) link._galleryAt[hostId] = DateTime.UtcNow;
                    }
                    link.FileReceived?.Invoke(link, new ReceivedFile(host.Id, host.Name, item.Path, (long)item.Size, item.SourceId, item.Clip));
                    break;
            }
        }

        public void Failed(string id, string reason)
        {
            link.Failed?.Invoke(link, $"An item from {link._hosts.Find(hostId)?.Name ?? "a computer"} could not be received: {reason}");
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            foreach (var watch in _watching.Values) watch.Cancel();
        }
        _stop.Cancel();
        _stop.Dispose();
    }
}
