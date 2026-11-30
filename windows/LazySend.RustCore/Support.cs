using System.Net;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using LazySend.Core;
using uniffi.lazy_link_ffi;
using LinkException = LazySend.Core.LinkException;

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

    // The Windows host serves on every interface it has, so only the peer is checked; the local address is for apps that listen on one kind of link.
    public bool AllowPeer(string address, string local)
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
/// The host's identity is the app's certificate, signed for by its own key: that key is kept by Windows and cannot be exported, so
/// the Rust core asks this signer for every handshake signature. The fingerprint is the certificate's, so phones that pinned it
/// keep trusting the computer.
/// </summary>
internal sealed class CertificateSigner(ECDsa key) : SendSigner
{
    private readonly object _gate = new();

    // Handshakes come in on several threads of the core, and a CNG key is not asked from two at once.
    public byte[] Sign(byte[] message)
    {
        try
        {
            lock (_gate) return key.SignData(message, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
        }
        catch (CryptographicException e)
        {
            throw new SendFailure.Invalid(e.Message);
        }
    }
}

internal static class RustIdentity
{
    /// <summary>The identity of <paramref name="certificate"/>. Throws <see cref="IOException"/> when its key cannot be used: a new key would unpair every phone, so none is made.</summary>
    public static SendIdentity From(X509Certificate2 certificate)
    {
        try
        {
            var key = certificate.GetECDsaPrivateKey() ?? throw new IOException("The phone link certificate has no ECDSA key this account can use.");
            if (key.KeySize != 256) throw new IOException("The phone link key is not a P-256 key.");
            var signer = new CertificateSigner(key);
            // A key that is gone, or that is not the certificate's, is found now and not at the first phone's handshake.
            var probe = RandomNumberGenerator.GetBytes(32);
            using var publicKey = certificate.GetECDsaPublicKey() ?? throw new IOException("The phone link certificate has no ECDSA public key.");
            if (!publicKey.VerifyData(probe, signer.Sign(probe), HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence))
            {
                throw new IOException("The phone link key does not belong to its certificate.");
            }
            return SendIdentity.FromSigner(certificate.RawData, signer);
        }
        catch (Exception e) when (e is CryptographicException or SendFailure)
        {
            throw new IOException($"The phone link key could not be used: {e.Message}", e);
        }
    }
}
