using System.Security.Cryptography.X509Certificates;
using LazySend.Core;

namespace LazySend.RustCore;

public static class RustLinks
{
    /// <summary>
    /// The host and the guest of the Rust core, on the state <see cref="StateMigration.ToRust"/> left in <paramref name="paths"/>.
    /// <paramref name="certificate"/> is the one the C# link serves, so the fingerprint phones pinned stays good. <paramref name="hosts"/> and <paramref name="pending"/> are the C# stores both cores use.
    /// </summary>
    public static (RustHostLink Host, RustGuestLink Guest) Create(SendPaths paths, X509Certificate2 certificate, HostStore hosts, PendingSends pending, string appVersion)
    {
        var guestHistory = new ReceivedHistory(paths.GuestHistoryFile);
        var host = RustHostLink.Open(paths, guestHistory, Environment.MachineName, certificate);
        var guest = new RustGuestLink(hosts, pending, guestHistory, () => host.History, () => host.ReceiveRoot, paths.GuestIndexDirectory,
                                      host.DesktopId, Environment.MachineName, appVersion);
        return (host, guest);
    }
}
