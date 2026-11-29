namespace LazySend.Core;

/// <summary>What the pairing window shows while a session is open: the code, the digits to compare and when it ends.</summary>
public sealed record PairingOffer(PairingUri Code, string Text, string ShortCodeText, string CheckCode, string MatchCode, DateTimeOffset Expires)
{
    public TimeSpan Remaining(DateTimeOffset now) => Expires > now ? Expires - now : TimeSpan.Zero;
}

/// <summary>A renewed certificate is of another key than the one the host serves; phones that pinned the old key would not trust it.</summary>
public sealed class CertificateKeyChangedException() : IOException("The renewed certificate is made on a new key.");

/// <summary>A computer announcing Lazy Send on the network: what its DNS-SD record says.</summary>
public sealed record NearbyHost(string Id, string Name, IReadOnlyList<string> Addresses, int Port);

/// <summary>A file a phone sent, now on this computer.</summary>
public sealed record ReceivedFile(string DeviceId, string DeviceName, string Path, long Size, string? SourceId, bool Clip = false);

/// <summary>
/// An unfinished send found at start. <paramref name="Wait"/> returns once the host answers, <paramref name="Run"/> checks
/// the file and sends the rest, and <paramref name="Drop"/> forgets the entry when the user cancels before Run.
/// </summary>
public sealed record ResumedSend(PendingSend Send, Func<CancellationToken, Task> Wait, Func<IProgress<long>?, CancellationToken, Task> Run, Action Drop);

/// <summary>The short code a computer shows to pair by typing.</summary>
public static class ShortCode
{
    public const int Length = 8;
    private const string Alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

    /// <summary>How long a pairing session stays open.</summary>
    public static readonly TimeSpan Lifetime = TimeSpan.FromMinutes(5);

    /// <summary>
    /// A short code as typed (any case, with dashes or spaces) in its canonical form; null when it is not
    /// 8 characters of the alphabet, which also tells it from a 22-character token.
    /// </summary>
    public static string? Normalize(string? text)
    {
        if (text is null || text.Length > 32) return null;
        var code = new System.Text.StringBuilder(Length);
        foreach (char c in text)
        {
            if (c is '-' or ' ') continue;
            char upper = c is >= 'a' and <= 'z' ? (char)(c - 32) : c;
            if (Alphabet.IndexOf(upper) < 0) return null;
            code.Append(upper);
        }
        return code.Length == Length ? code.ToString() : null;
    }
}

/// <summary>Something the computer wants a phone to have. A file stays where it is on the computer and is read when the phone downloads it.</summary>
public sealed class OutboxItem
{
    public string Id { get; set; } = "";
    public string DeviceId { get; set; } = "";
    public string Kind { get; set; } = "";
    public string? Text { get; set; }
    public string? Url { get; set; }
    public string? Path { get; set; }
    public string? Name { get; set; }
    public long? Size { get; set; }
    public string? Mime { get; set; }
    public string? SourceId { get; set; }
    public DateTimeOffset? Taken { get; set; }
    public bool Clip { get; set; }
    public DateTimeOffset Queued { get; set; }
}

/// <summary>What a link has to look like to be kept or sent.</summary>
public static class ReceivedLinks
{
    public const int MaxUrlLength = 8192;

    /// <summary>An absolute http or https address of at most <see cref="MaxUrlLength"/> characters. Other schemes are refused because the app opens what arrives.</summary>
    public static bool IsAcceptable(string? url) =>
        url is { Length: > 0 and <= MaxUrlLength }
        && Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https";
}

/// <summary>The source ids received from each phone: what a gallery sync or a cable import asks before taking a file again.</summary>
public interface IReceivedIndex
{
    bool Contains(string deviceId, string sourceId);
    void Add(string deviceId, string sourceId);
}
