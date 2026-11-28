using LazySend.Core;

namespace LazySend.RustCore;

public static class RustLinks
{
    /// <summary>
    /// The host and the guest of the Rust core, on the state <see cref="StateMigration.ToRust"/> left in <paramref name="paths"/>.
    /// <paramref name="hosts"/> and <paramref name="pending"/> are the C# stores both cores use.
    /// </summary>
    public static (IHostLink Host, IGuestLink Guest) Create(SendPaths paths, HostStore hosts, PendingSends pending, string appVersion)
    {
        var guestHistory = new ReceivedHistory(paths.GuestHistoryFile);
        var host = RustHostLink.Open(paths, guestHistory, Environment.MachineName);
        var guest = new RustGuestLink(hosts, pending, guestHistory, () => host.History, () => host.ReceiveRoot, paths.GuestIndexDirectory,
                                      host.DesktopId, Environment.MachineName, appVersion);
        return (host, guest);
    }
}
