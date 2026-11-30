using System.IO;
using System.Security.Cryptography.X509Certificates;
using LazySend.Core;
using LazySend.RustCore;

namespace LazySend.App.Services;

/// <summary>Puts the phone link together on the Rust core, after moving over the state an earlier build kept.</summary>
internal static class LinkStart
{
    /// <summary>Opens the link; tests replace it.</summary>
    internal static Func<SendPaths, X509Certificate2, HostStore, PendingSends, string, (RustHostLink Host, RustGuestLink Guest)> Open { get; set; } =
        RustLinks.Create;

    /// <summary>Throws <see cref="LinkStartException"/> when the link cannot start, with what failed and where the files are.</summary>
    public static (RustHostLink Host, RustGuestLink Guest) Create(SendPaths paths, X509Certificate2 certificate, string appVersion)
    {
        var hosts = new HostStore(Path.Combine(paths.Settings, "hosts.json"));
        var pending = new PendingSends(paths.PendingFile);
        try
        {
            StateMigration.ToRust(paths);
            return Open(paths, certificate, hosts, pending, appVersion);
        }
        catch (Exception e) when (CouldNotStart(e))
        {
            Log(paths, "The phone link could not start", e);
            throw new LinkStartException($"Lazy Send could not start its phone link: {e.Message} Nothing was lost. The files are in {paths.State} and {paths.Settings}.", e);
        }
    }

    /// <summary>
    /// What a link that cannot start throws: its state, its key, or its native library (a library that is missing or is not the
    /// right one comes out of the binding's static constructor as a <see cref="TypeInitializationException"/>).
    /// </summary>
    private static bool CouldNotStart(Exception e) =>
        e is IOException or UnauthorizedAccessException or InvalidOperationException or FormatException or ArgumentOutOfRangeException
            or System.Text.Json.JsonException or System.Security.Cryptography.CryptographicException or DllNotFoundException
            or EntryPointNotFoundException or BadImageFormatException or TypeInitializationException or LinkException;

    internal const long MaxLogBytes = 64 * 1024;

    internal static void Log(SendPaths paths, string what, Exception error)
    {
        System.Diagnostics.Trace.TraceWarning($"{what}: {error.Message}");
        try
        {
            Directory.CreateDirectory(paths.State);
            string log = Path.Combine(paths.State, "errors.txt");
            // Only the latest of a log that grows past a few screens is of use.
            if (File.Exists(log) && new FileInfo(log).Length > MaxLogBytes) File.Delete(log);
            File.AppendAllText(log, $"{DateTime.Now:g}\n{what}\n{error}\n\n");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Nowhere to write it; the trace has it.
        }
    }
}

/// <summary>The phone link cannot start; the message says what and where, and the app tells the person and quits.</summary>
public sealed class LinkStartException(string message, Exception inner) : Exception(message, inner);
