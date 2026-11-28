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
            try
            {
                StateMigration.ToRust(paths);
                return LazySend.RustCore.RustLinks.Create(paths, certificate, hosts, pending, appVersion);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException or FormatException
                                          or System.Text.Json.JsonException or System.Security.Cryptography.CryptographicException
                                          or DllNotFoundException or BadImageFormatException)
            {
                Log(paths, "The Rust phone link could not start, so the C# one is used", e);
            }
        }
#endif
        try
        {
            StateMigration.ToCSharp(paths);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or FormatException or System.Text.Json.JsonException)
        {
            // The files stay as they were and are tried again at the next start.
            Log(paths, "The state of the Rust phone link could not be moved back", e);
        }
        var service = new LinkService(paths, certificate, new LinkServerOptions { AllowPeer = LocalNetworks.IsAllowedPeer });
        var guest = new GuestService(hosts, service.History, service.Settings, pending, service.Devices.DesktopId, Environment.MachineName, appVersion);
        return (new CsHostLink(service), new CsGuestLink(guest));
    }

    internal static void Log(SendPaths paths, string what, Exception error)
    {
        System.Diagnostics.Trace.TraceWarning($"{what}: {error.Message}");
        try
        {
            Directory.CreateDirectory(paths.State);
            File.AppendAllText(Path.Combine(paths.State, "errors.txt"), $"{DateTime.Now:g}\n{what}\n{error}\n\n");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Nowhere to write it; the trace has it.
        }
    }
}
