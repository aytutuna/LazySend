using System.Security.Cryptography.X509Certificates;
using LazySend.Core;

namespace LazySend.RustCore;

public static class RustLinks
{
    /// <summary>
    /// The host and the guest of the link, on the state <see cref="StateMigration.ToRust"/> left in <paramref name="paths"/>.
    /// <paramref name="certificate"/> is the app's own certificate, served through its key without the core ever holding it, so the
    /// fingerprint phones pinned stays good. <paramref name="hosts"/> and <paramref name="pending"/> are the app's stores of the computers
    /// this one is a guest of and of the sends not finished.
    /// </summary>
    public static (RustHostLink Host, RustGuestLink Guest) Create(SendPaths paths, X509Certificate2 certificate, HostStore hosts, PendingSends pending, string appVersion)
    {
        return Guard(() =>
        {
            var guestHistory = new ReceivedHistory(paths.GuestHistoryFile);
            var host = RustHostLink.Open(paths, guestHistory, Environment.MachineName, certificate);
            try
            {
                var guest = new RustGuestLink(hosts, pending, guestHistory, () => host.History, () => host.ReceiveRoot, paths.GuestIndexDirectory,
                                              host.DesktopId, Environment.MachineName, appVersion);
                return (host, guest);
            }
            catch
            {
                // The host is listening and holds its folder; it is closed before the failure goes on.
                Task.Run(async () => await host.DisposeAsync()).GetAwaiter().GetResult();
                throw;
            }
        });
    }

    /// <summary>
    /// What the binding throws outside the failures it names (an internal error of the core, a callback that failed) is an
    /// <see cref="IOException"/> here, so the app can say that its link could not start.
    /// </summary>
    internal static T Guard<T>(Func<T> open)
    {
        try
        {
            return open();
        }
        catch (uniffi.lazy_link_ffi.UniffiException e)
        {
            throw new IOException($"The link core failed: {e.Message}", e);
        }
    }
}
