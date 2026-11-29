using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace LazySend.Core;

/// <summary>
/// The link between a paired phone and the desktop: HTTP/1.1 over TLS, the phone always opening the
/// connection. The Rust core speaks it; this holds the constants the app needs, the error codes and the pairing request.
/// </summary>
public static class Protocol
{
    public const int Version = 1;
    public const string ServiceType = "_lazysend._tcp";
    public const string ServiceName = "lazysend";
    public const int DefaultPort = 52734;

    public const string PairPath = "/v1/pair";

    public const string TxtVersionKey = "v";
    public const string TxtIdKey = "id";
    public const string TxtNameKey = "n";
    /// <summary>The longest name in the TXT record, in UTF-8 bytes, so a record stays well under a packet.</summary>
    public const int MaxTxtNameBytes = 64;

    public const int MaxTextBytes = 1024 * 1024;
    public const int MaxSourceIdLength = 256;
    public const int MaxOutboxWaitSeconds = 25;

    public static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        PropertyNameCaseInsensitive = true,
    };

    /// <summary>A phone's, desktop's or item's id: 8 to 64 letters, digits, '-' and '_', so it is safe as a file name.</summary>
    public static bool IsValidId(string? id)
    {
        if (id is null || id.Length < 8 || id.Length > 64) return false;
        foreach (char c in id)
        {
            if (!(c is >= 'a' and <= 'z' or >= 'A' and <= 'Z' or >= '0' and <= '9' or '-' or '_')) return false;
        }
        return true;
    }

    /// <summary>The DNS-SD TXT entries for a computer: the protocol version, its id and its name cut to <see cref="MaxTxtNameBytes"/>.</summary>
    public static List<KeyValuePair<string, string>> TxtRecords(string desktopId, string name)
    {
        var text = new StringBuilder();
        int bytes = 0;
        foreach (var rune in DeviceText.CleanName(name).EnumerateRunes())
        {
            if (bytes + rune.Utf8SequenceLength > MaxTxtNameBytes) break;
            bytes += rune.Utf8SequenceLength;
            text.Append(rune.ToString());
        }
        List<KeyValuePair<string, string>> txt = [new(TxtVersionKey, Version.ToString()), new(TxtIdKey, desktopId)];
        if (text.Length > 0) txt.Add(new(TxtNameKey, text.ToString()));
        return txt;
    }

    public static string NewId() => Guid.NewGuid().ToString("N");

    /// <summary>A fresh send id: 22 base64url characters from 16 random bytes.</summary>
    public static string NewSendId() => EncodeBase64Url(RandomNumberGenerator.GetBytes(16));

    public static string EncodeBase64Url(ReadOnlySpan<byte> data) =>
        Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    /// <summary>The bytes of base64url text without padding; null for anything else, stray bits included.</summary>
    public static byte[]? DecodeBase64Url(string? text)
    {
        if (text is null || text.Length % 4 == 1) return null;
        foreach (char c in text)
        {
            if (!(c is >= 'a' and <= 'z' or >= 'A' and <= 'Z' or >= '0' and <= '9' or '-' or '_')) return null;
        }
        string padded = text.Replace('-', '+').Replace('_', '/').PadRight((text.Length + 3) / 4 * 4, '=');
        try
        {
            byte[] bytes = Convert.FromBase64String(padded);
            return EncodeBase64Url(bytes) == text ? bytes : null;
        }
        catch (FormatException)
        {
            return null;
        }
    }
}

/// <summary>The codes a host answers a refusal with.</summary>
public static class ErrorCode
{
    public const string Unauthorized = "unauthorized";
    public const string PairingClosed = "pairingClosed";
    public const string TokenInvalid = "tokenInvalid";
    public const string TokenExpired = "tokenExpired";
    public const string TokenUsed = "tokenUsed";
    public const string Declined = "declined";
    public const string TooManyDevices = "tooManyDevices";
    public const string TooLarge = "tooLarge";
    public const string RateLimited = "rateLimited";
    public const string NotFound = "notFound";
    public const string MethodNotAllowed = "methodNotAllowed";
    public const string BadRequest = "badRequest";
    public const string LengthRequired = "lengthRequired";
    public const string Busy = "busy";
    public const string OffsetMismatch = "offsetMismatch";
    public const string HashMismatch = "hashMismatch";
    public const string DiskFull = "diskFull";
    public const string RangeNotSatisfiable = "rangeNotSatisfiable";
    public const string Changed = "changed";
    public const string ServerError = "serverError";
}

/// <summary>The body of <c>POST /v1/pair</c>.</summary>
public sealed record PairRequest(string Token = "", string PhoneId = "", string PhoneName = "", string Platform = "", string AppVersion = "")
{
    public const int MaxNameBytes = 128;
}

public static class ItemKind
{
    public const string Text = "text";
    public const string Link = "link";
    public const string File = "file";
}
