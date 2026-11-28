using System.Net;
using System.Security.Cryptography;
using System.Text.Json;
using LazySend.Core;
using uniffi.lazy_link_ffi;
using LinkException = LazySend.Core.LinkException;
using PairingSession = LazySend.Core.PairingSession;

namespace LazySend.RustCore;

/// <summary>What only Windows knows, for the Rust core.</summary>
internal sealed class WindowsPlatform : SendPlatform
{
    public ulong FreeBytes(string path)
    {
        try
        {
            return (ulong)new DriveInfo(Path.GetPathRoot(Path.GetFullPath(path))!).AvailableFreeSpace;
        }
        catch (Exception e) when (e is ArgumentException or IOException or UnauthorizedAccessException)
        {
            // A network share has no drive figure; the write itself fails when it is full.
            return ulong.MaxValue;
        }
    }

    public int LocalOffsetSeconds(long atMs)
    {
        try
        {
            return (int)TimeZoneInfo.Local.GetUtcOffset(DateTimeOffset.FromUnixTimeMilliseconds(atMs)).TotalSeconds;
        }
        catch (ArgumentOutOfRangeException)
        {
            return 0;
        }
    }

    public string[] Addresses() => [.. LocalNetworks.PairingAddresses()];

    public bool AllowPeer(string address)
    {
        int zone = address.IndexOf('%');
        return IPAddress.TryParse(zone < 0 ? address : address[..zone], out var remote) && LocalNetworks.IsAllowedPeer(remote);
    }
}

internal static class Failures
{
    /// <summary>The exception the app's code already knows how to word, for what the Rust core reported.</summary>
    public static Exception ToException(SendFailure failure) => failure switch
    {
        SendFailure.Refused r => new LinkException(r.status, r.code, r.reason, r.offset),
        SendFailure.DiskFull d => new LinkException(507, ErrorCode.DiskFull, d.reason),
        SendFailure.FolderUnusable u => new IOException(u.reason),
        SendFailure.Network n => new IOException(n.reason),
        SendFailure.Invalid i => new InvalidOperationException(i.reason),
        _ => new IOException(failure.Message),
    };

    /// <summary>Whether the core stopped because the caller cancelled it.</summary>
    public static bool IsCancelled(SendFailure failure) => failure is SendFailure.Network { reason: "cancelled" };

    public static DateTimeOffset? Time(long? milliseconds) => milliseconds is { } ms ? DateTimeOffset.FromUnixTimeMilliseconds(ms) : null;

    public static PairedDevice Device(SendDevice d) => new()
    {
        Id = d.Id,
        Name = d.Name,
        Platform = d.Platform,
        AppVersion = d.AppVersion,
        Paired = Time(d.PairedMs),
        LastSeen = Time(d.LastSeenMs),
    };

    public static OutboxItem Outbox(SendOutboxItem i) => new()
    {
        Id = i.Id,
        DeviceId = i.DeviceId,
        Kind = i.Kind,
        Text = i.Text,
        Url = i.Url,
        Path = i.Path,
        Name = i.Name,
        Size = i.Size,
        Mime = i.Mime,
        SourceId = i.SourceId,
        Taken = Time(i.TakenMs),
        Clip = i.Clip,
        Queued = DateTimeOffset.FromUnixTimeMilliseconds(i.QueuedMs),
    };
}

/// <summary>
/// The Rust host's key and certificate. The C# link's key lives in the Windows certificate store as a key that cannot be
/// exported, which the Rust core cannot use, so it has a key of its own: made on first use and kept protected for this user.
/// </summary>
internal static class RustIdentity
{
    private sealed class IdentityFile
    {
        public string Certificate { get; set; } = "";
        public string ProtectedKey { get; set; } = "";
    }

    public static SendIdentity Load(SendPaths paths, string name)
    {
        string path = Path.Combine(paths.State, "rust-identity.json");
        try
        {
            var file = JsonSerializer.Deserialize<IdentityFile>(File.ReadAllBytes(path));
            if (file is { Certificate.Length: > 0, ProtectedKey.Length: > 0 })
            {
                byte[] key = ProtectedData.Unprotect(Convert.FromBase64String(file.ProtectedKey), null, DataProtectionScope.CurrentUser);
                return SendIdentity.FromDer(Convert.FromBase64String(file.Certificate), key);
            }
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException or JsonException or FormatException or CryptographicException or SendFailure)
        {
            // None yet, or one that cannot be read on this account: a new one is made, and phones pair with it again.
        }
        var identity = SendIdentity.Generate(name);
        Directory.CreateDirectory(paths.State);
        var stored = new IdentityFile
        {
            Certificate = Convert.ToBase64String(identity.CertificateDer()),
            ProtectedKey = Convert.ToBase64String(ProtectedData.Protect(identity.KeyPkcs8Der(), null, DataProtectionScope.CurrentUser)),
        };
        string temp = path + ".tmp";
        File.WriteAllBytes(temp, JsonSerializer.SerializeToUtf8Bytes(stored));
        File.Move(temp, path, overwrite: true);
        return identity;
    }
}
