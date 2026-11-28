using System.IO;
using System.Security.Cryptography.X509Certificates;
using LazySend.Core;

namespace LazySend.App.Services;

/// <summary>Puts the phone link together on the core the settings ask for, after moving the state to that core's files.</summary>
internal static class LinkFactory
{
    /// <summary>Whether this build carries the Rust core.</summary>
    public const bool RustBuiltIn =
#if RUST_LINK
        true;
#else
        false;
#endif

    public static (IHostLink Host, IGuestLink Guest) Create(SendPaths paths, X509Certificate2 certificate, bool rust, string appVersion)
    {
        var hosts = new HostStore(Path.Combine(paths.Settings, "hosts.json"));
        var pending = new PendingSends(paths.PendingFile);
#if RUST_LINK
        if (rust)
        {
            StateMigration.ToRust(paths);
            return LazySend.RustCore.RustLinks.Create(paths, hosts, pending, appVersion);
        }
#endif
        StateMigration.ToCSharp(paths);
        var service = new LinkService(paths, certificate, new LinkServerOptions { AllowPeer = LocalNetworks.IsAllowedPeer });
        var guest = new GuestService(hosts, service.History, service.Settings, pending, service.Devices.DesktopId, Environment.MachineName, appVersion);
        return (new CsHostLink(service), new CsGuestLink(guest));
    }
}
