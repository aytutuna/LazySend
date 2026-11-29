using System.Text;
using System.Text.Json;
using LazySend.Core;

namespace LazySend.Core.Tests;

/// <summary>
/// The pieces of the phone link that the app still has in C# (reading a pairing code, the digits both screens show, short codes, names
/// and ids), run through every case of testdata/link. The Rust core and the Swift and Kotlin code run the same data, so one answer
/// holds on every platform.
/// </summary>
public class SharedVectorTests
{
    private static JsonElement Load(string file)
    {
        string? dir = AppContext.BaseDirectory;
        while (dir is not null && !File.Exists(Path.Combine(dir, "testdata", "link", file))) dir = Path.GetDirectoryName(dir);
        if (dir is null) throw new FileNotFoundException(file);
        return JsonDocument.Parse(File.ReadAllBytes(Path.Combine(dir, "testdata", "link", file))).RootElement;
    }

    private static string? Str(JsonElement e, string name) => e.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null ? v.GetString() : null;

    [Fact]
    public void PairingCodesAreReadAsTheDataSays()
    {
        var failures = new List<string>();
        foreach (var c in Load("pairing-uris.json").GetProperty("cases").EnumerateArray())
        {
            string name = c.GetProperty("name").GetString()!;
            string result = c.GetProperty("result").GetString()!;
            var uri = PairingUri.TryParse(c.GetProperty("uri").GetString()!, out var error);
            if (result != "ok")
            {
                if (uri is not null || !string.Equals(error!.Kind.ToString(), result, StringComparison.OrdinalIgnoreCase))
                {
                    failures.Add($"{name}: expected {result}, got {(uri is null ? error!.Kind.ToString() : "a code")}");
                }
                continue;
            }
            if (uri is null)
            {
                failures.Add($"{name}: refused with {error!.Kind}");
                continue;
            }
            var p = c.GetProperty("pairing");
            bool same = uri.DesktopId == p.GetProperty("desktopId").GetString() && uri.Name == p.GetProperty("name").GetString()
                        && uri.Fingerprint == p.GetProperty("fingerprint").GetString() && uri.Port == p.GetProperty("port").GetInt32()
                        && uri.Token == p.GetProperty("token").GetString()
                        && uri.Addresses.SequenceEqual(p.GetProperty("addresses").EnumerateArray().Select(a => a.GetString()!))
                        && SpkiFingerprint.Spaced(SpkiFingerprint.CheckCode(uri.FingerprintBytes!)) == p.GetProperty("checkCode").GetString();
            if (!same) failures.Add($"{name}: the parts differ");
            if (PairingUri.Parse(uri.Format()) != uri) failures.Add($"{name}: formatting and reading again gives another code");
        }
        Assert.True(failures.Count == 0, string.Join(Environment.NewLine, failures));
    }

    [Fact]
    public void CheckCodesMatch()
    {
        var cases = Load("check-codes.json").GetProperty("cases").EnumerateArray().ToList();
        Assert.NotEmpty(cases);
        foreach (var c in cases)
        {
            byte[] fingerprint = c.GetProperty("fingerprint").EnumerateArray().Select(b => (byte)b.GetInt32()).ToArray();
            Assert.Equal(c.GetProperty("checkCode").GetString(), SpkiFingerprint.Spaced(SpkiFingerprint.CheckCode(fingerprint)));
            Assert.Equal(c.GetProperty("matchCode").GetString(),
                         SpkiFingerprint.Spaced(SpkiFingerprint.MatchCode(fingerprint, c.GetProperty("shortCode").GetString()!)));
        }
    }

    [Fact]
    public void ShortCodesAreNormalizedAsTheDataSays()
    {
        var data = Load("short-codes.json");
        Assert.Equal("0123456789ABCDEFGHJKMNPQRSTVWXYZ", data.GetProperty("alphabet").GetString());
        Assert.Equal(data.GetProperty("lifetimeSeconds").GetInt32(), (int)ShortCode.Lifetime.TotalSeconds);
        var failures = new List<string>();
        var cases = data.GetProperty("normalize").EnumerateArray().ToList();
        Assert.NotEmpty(cases);
        foreach (var n in cases)
        {
            string? typed = Str(n, "typed");
            string? expected = Str(n, "canonical");
            if (ShortCode.Normalize(typed) != expected) failures.Add($"normalize \"{typed}\": expected {expected ?? "nothing"}");
        }
        Assert.True(failures.Count == 0, string.Join(Environment.NewLine, failures));
    }

    [Fact]
    public void NamesAndIdsAreMadeSafeAsTheDataSays()
    {
        var data = Load("names.json");
        int maxBytes = data.GetProperty("maxFileNameBytes").GetInt32();
        var failures = new List<string>();
        foreach (var c in data.GetProperty("cleanFileName").EnumerateArray())
        {
            string? name = Str(c, "name");
            string clean = FileNames.Clean(name);
            string label = $"\"{name}\" became \"{clean}\"";
            if (clean.Length == 0 || Encoding.UTF8.GetByteCount(clean) > maxBytes) failures.Add($"{label}: empty or too long");
            if (clean.Any(ch => ch is '/' or '\\' or ':' || ch < 0x20 || ch is >= (char)0x7F and <= (char)0x9F)) failures.Add($"{label}: a separator or control character is left");
            if (clean.EndsWith('.') || clean.EndsWith(' ')) failures.Add($"{label}: ends with a dot or space");
            if (!IsWellFormed(clean)) failures.Add($"{label}: not well-formed text");
            if (Str(c, "keep") is { } keep && !clean.EndsWith(keep)) failures.Add($"{label}: lost {keep}");
            if (Str(c, "exact") is { } exact && clean != exact) failures.Add($"{label}: expected {exact}");
        }
        foreach (var id in data.GetProperty("validIds").EnumerateArray()) if (!Protocol.IsValidId(id.GetString())) failures.Add($"id {id} refused");
        foreach (var id in data.GetProperty("invalidIds").EnumerateArray()) if (Protocol.IsValidId(id.GetString())) failures.Add($"id {id} accepted");
        Assert.True(failures.Count == 0, string.Join(Environment.NewLine, failures));
    }

    private static bool IsWellFormed(string text)
    {
        for (int i = 0; i < text.Length; i++)
        {
            if (char.IsHighSurrogate(text[i]) && i + 1 < text.Length && char.IsLowSurrogate(text[i + 1])) i++;
            else if (char.IsSurrogate(text[i])) return false;
        }
        return true;
    }
}
