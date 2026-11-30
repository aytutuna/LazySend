using System.Text;

namespace LazySend.Core;

/// <summary>A phone paired with this computer, as the host lists it.</summary>
public sealed class PairedDevice
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    /// <summary>"ios", "android"…, as the phone said.</summary>
    public string Platform { get; set; } = "";
    public string AppVersion { get; set; } = "";
    public DateTimeOffset? Paired { get; set; }
    public DateTimeOffset? LastSeen { get; set; }
}

/// <summary>How a device's own words are made safe to keep and to show.</summary>
public static class DeviceText
{
    /// <summary>A name as kept: control characters removed, trimmed, cut to <see cref="PairRequest.MaxNameBytes"/> UTF-8 bytes.</summary>
    public static string CleanName(string? name)
    {
        var text = new StringBuilder();
        int bytes = 0;
        foreach (var rune in (name ?? "").EnumerateRunes())
        {
            if (rune.Value < 0x20 || rune.Value is >= 0x7F and <= 0x9F) continue;
            if (bytes + rune.Utf8SequenceLength > PairRequest.MaxNameBytes) break;
            bytes += rune.Utf8SequenceLength;
            text.Append(rune.ToString());
        }
        return text.ToString().Trim();
    }

    /// <summary>The device type as the pairing question shows it: one of the known names, or empty.</summary>
    public static string KnownPlatform(string? platform) => (platform ?? "").Trim().ToLowerInvariant() switch
    {
        "ios" or "iphone" => "iPhone",
        "ipad" or "ipados" => "iPad",
        "android" => "Android",
        "windows" => "Windows",
        "mac" or "macos" => "Mac",
        _ => "",
    };

    /// <summary>The question the PC asks when a device wants to pair; the device's own words reach it only through the cleaned name and a known type.</summary>
    public static string ApprovalText(PairRequest request, string match)
    {
        string known = KnownPlatform(request.Platform);
        string kind = known.Length > 0 ? $" ({known})" : "";
        return $"\"{CleanName(request.PhoneName)}\"{kind} wants to pair with this PC. Allow it only if you just scanned the code yourself and {SpkiFingerprint.Spaced(match)} is the code it shows too.";
    }
}
