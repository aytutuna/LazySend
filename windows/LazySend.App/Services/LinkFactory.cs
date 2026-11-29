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

#if RUST_LINK
    /// <summary>Opens the Rust core on its state; tests replace it.</summary>
    internal static Func<SendPaths, X509Certificate2, HostStore, PendingSends, string, (IHostLink Host, IGuestLink Guest)> OpenRust { get; set; } =
        LazySend.RustCore.RustLinks.Create;
#endif

    public static (IHostLink Host, IGuestLink Guest) Create(SendPaths paths, X509Certificate2 certificate, bool rust, string appVersion)
    {
        var hosts = new HostStore(Path.Combine(paths.Settings, "hosts.json"));
        var pending = new PendingSends(paths.PendingFile);
        bool rustFailed = false;
#if RUST_LINK
        if (rust)
        {
            try
            {
                StateMigration.ToRust(paths);
                return OpenRust(paths, certificate, hosts, pending, appVersion);
            }
            catch (Exception e) when (RustCouldNotStart(e))
            {
                rustFailed = true;
                Log(paths, "The Rust phone link could not start", e);
            }
        }
#endif
        // While the mode says "rust" the Rust state is the current one: the C# files are behind it, and C# running on them
        // would be overwritten by the next move back. They are used only once the state has been moved back to them.
        if (StateMigration.LastMode(paths) == StateMigration.Rust)
        {
            try
            {
                StateMigration.ToCSharp(paths);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or FormatException or System.Text.Json.JsonException)
            {
                Log(paths, "The state of the Rust phone link could not be moved back", e);
#if RUST_LINK
                if (!rustFailed)
                {
                    try
                    {
                        return OpenRust(paths, certificate, hosts, pending, appVersion);
                    }
                    catch (Exception again) when (RustCouldNotStart(again))
                    {
                        Log(paths, "The Rust phone link could not start", again);
                    }
                }
#endif
                throw new LinkStartException($"Lazy Send ran its phone link on its new core last time, and its files could not be moved back: {e.Message} "
                                             + $"Nothing was changed. The files are in {paths.State} and {paths.Settings}. Free that folder or run the new core again.", e);
            }
        }
        var service = new LinkService(paths, certificate, new LinkServerOptions { AllowPeer = LocalNetworks.IsAllowedPeer });
        var guest = new GuestService(hosts, service.History, service.Settings, pending, service.Devices.DesktopId, Environment.MachineName, appVersion);
        return (new CsHostLink(service), new CsGuestLink(guest));
    }

    /// <summary>
    /// What a Rust core that cannot start throws: its state, its key, or its native library (a library that is missing or is not
    /// the right one comes out of the binding's static constructor as a <see cref="TypeInitializationException"/>).
    /// </summary>
    private static bool RustCouldNotStart(Exception e) =>
        e is IOException or UnauthorizedAccessException or InvalidOperationException or FormatException or System.Text.Json.JsonException
            or System.Security.Cryptography.CryptographicException or DllNotFoundException or EntryPointNotFoundException or BadImageFormatException
            or TypeInitializationException;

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

/// <summary>The phone link cannot start on either core without risking what is kept; the message says what and where.</summary>
public sealed class LinkStartException(string message, Exception inner) : Exception(message, inner);
