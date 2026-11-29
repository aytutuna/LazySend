using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace LazySend.Core;

/// <summary>Where Lazy Send keeps its files: settings under %APPDATA%, state under %LOCALAPPDATA%, received files in Downloads.</summary>
public sealed record SendPaths(string Settings, string State, string DefaultReceiveRoot)
{
    public static SendPaths Default => new(
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Lazy Send"),
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Lazy Send"),
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads", "Lazy Send"));

    public string DevicesFile => Path.Combine(Settings, "devices.json");
    public string SettingsFile => Path.Combine(Settings, "settings.json");
    public string HistoryFile => Path.Combine(State, "history.json");
    public string IncomingDirectory => Path.Combine(State, "incoming");
    public string IndexDirectory => Path.Combine(State, "index");
    /// <summary>The gallery files received as a guest, apart from what phones sent to this computer as a host.</summary>
    public string GuestIndexDirectory => Path.Combine(State, "guest-index");
    public string PendingFile => Path.Combine(State, "pending.json");
    public string OutboxFile => Path.Combine(State, "outbox.json");
    public string UsbFoldersFile => Path.Combine(State, "usb-folders.json");
    /// <summary>What the Rust core keeps: devices.json, history.json, outbox.json, incoming and index.</summary>
    public string RustDirectory => Path.Combine(State, "rust");
    /// <summary>The texts and links this computer received as a guest, kept apart from the host's own history.</summary>
    public string GuestHistoryFile => Path.Combine(State, "guest-history.json");
}

public sealed class SendSettingsFile
{
    /// <summary>The folder received files go under; "" for the default in Downloads.</summary>
    public string ReceiveFolder { get; set; } = "";
}

public sealed class SendSettings(SendPaths paths)
{
    private readonly object _gate = new();
    private SendSettingsFile _file = JsonFile.Load<SendSettingsFile>(paths.SettingsFile);

    public string GuestIndexDirectory => paths.GuestIndexDirectory;

    /// <summary>The folder received files go under, one folder per phone inside it.</summary>
    public string ReceiveRoot
    {
        get
        {
            lock (_gate) return _file.ReceiveFolder.Length > 0 ? _file.ReceiveFolder : paths.DefaultReceiveRoot;
        }
        set
        {
            lock (_gate)
            {
                _file.ReceiveFolder = value == paths.DefaultReceiveRoot ? "" : value;
                JsonFile.Save(paths.SettingsFile, _file);
            }
        }
    }
}

/// <summary>JSON files written whole through a temporary file, so a crash leaves the old one or the new one.</summary>
internal static class JsonFile
{
    private static readonly JsonSerializerOptions Options = new(Protocol.Json) { WriteIndented = true };

    /// <summary>The file's value; a new one when there is no file, and a file that does not read is kept as .bad.</summary>
    public static T Load<T>(string path) where T : class, new()
    {
        byte[] data;
        try
        {
            data = File.ReadAllBytes(path);
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            return new T();
        }
        try
        {
            return JsonSerializer.Deserialize<T>(data, Options) ?? new T();
        }
        catch (Exception e) when (e is JsonException or DecoderFallbackException)
        {
            File.Move(path, path + ".bad", overwrite: true);
            return new T();
        }
    }

    public static void Save<T>(string path, T value)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        string temp = path + ".tmp";
        File.WriteAllBytes(temp, JsonSerializer.SerializeToUtf8Bytes(value, Options));
        File.Move(temp, path, overwrite: true);
    }
}

/// <summary>Names from phones made safe as Windows file and folder names.</summary>
public static class FileNames
{
    public const int MaxBytes = 240;

    private static readonly string[] ReservedDeviceNames =
        ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", .. Enumerable.Range(0, 10).Select(i => $"COM{i}"), .. Enumerable.Range(0, 10).Select(i => $"LPT{i}"),
         .. "¹²³".SelectMany(d => new[] { $"COM{d}", $"LPT{d}" })];

    // A right-to-left override makes "invoice\u202efdp.exe" read as "invoiceexe.pdf".
    private static bool IsBidiControl(int value) => value is 0x061C or 0x200E or 0x200F or (>= 0x202A and <= 0x202E) or (>= 0x2066 and <= 0x2069);

    /// <summary>
    /// A name that can be created: path separators and characters Windows refuses become '_', trailing
    /// dots and spaces go, a device name such as NUL gets '_' in front, and the stem is cut so the whole
    /// is at most <see cref="MaxBytes"/> UTF-8 bytes (room for " (2)"). Empty names become <paramref name="fallback"/>.
    /// </summary>
    public static string Clean(string? name, string fallback = "file")
    {
        var text = new StringBuilder();
        foreach (var rune in (name ?? "").EnumerateRunes())
        {
            bool bad = rune.Value < 0x20 || rune.Value is >= 0x7F and <= 0x9F || IsBidiControl(rune.Value) || (rune.Value < 0x80 && "<>:\"/\\|?*".Contains((char)rune.Value));
            text.Append(bad ? "_" : rune.ToString());
        }
        string cleaned = text.ToString().Trim().TrimEnd('.', ' ');
        if (cleaned.Length == 0) cleaned = fallback;
        string extension = Path.GetExtension(cleaned);
        string stem = cleaned[..^extension.Length];
        if (stem.Length == 0) (stem, extension) = (cleaned, "");
        if (Encoding.UTF8.GetByteCount(extension) > 32) extension = "";
        int budget = MaxBytes - Encoding.UTF8.GetByteCount(extension);
        stem = Cut(stem, budget);
        // Windows reads everything before the first dot as the device name, so NUL.tar.gz is as reserved as NUL.
        // Checked after the cut, which can leave a bare device name behind spaces that were cut off.
        if (ReservedDeviceNames.Contains((stem + extension).Split('.')[0].TrimEnd(' '), StringComparer.OrdinalIgnoreCase)) stem = Cut("_" + stem, budget);
        return (stem.Length == 0 ? fallback : stem) + extension;
    }

    private static string Cut(string stem, int budget)
    {
        int bytes = 0, length = 0;
        foreach (var rune in stem.EnumerateRunes())
        {
            if (bytes + rune.Utf8SequenceLength > budget) break;
            bytes += rune.Utf8SequenceLength;
            length += rune.Utf16SequenceLength;
        }
        return stem[..length].TrimEnd('.', ' ');
    }

    /// <summary>
    /// Whether <paramref name="directory"/> already holds this file under <c>name</c>, <c>name (2)</c>… with the same size and,
    /// when <paramref name="sha256"/> is given, the same content. A library file that is already there is noted, not saved twice.
    /// </summary>
    public static bool HasCopy(string directory, string name, long size, string? sha256)
    {
        string extension = Path.GetExtension(name);
        string stem = name[..^extension.Length];
        string candidate = name;
        for (int n = 2; File.Exists(Path.Combine(directory, candidate)); candidate = $"{stem} ({n++}){extension}")
        {
            string path = Path.Combine(directory, candidate);
            try
            {
                if (new FileInfo(path).Length != size) continue;
                if (sha256 is null) return true;
                using var stream = File.OpenRead(path);
                if (Convert.ToHexStringLower(SHA256.HashData(stream)) == sha256) return true;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // Unreadable: treated as not the same file.
            }
        }
        return false;
    }

    /// <summary>Tags the file as coming from the internet zone, so SmartScreen and Office checks apply to what a phone sends (.exe, .lnk, .url…).</summary>
    public static void MarkAsDownloaded(string path)
    {
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            File.WriteAllText(path + ":Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n");
        }
        catch (NotSupportedException)
        {
            // A file system without alternate streams.
        }
    }

    /// <summary>The first of <c>name</c>, <c>name (2)</c>, <c>name (3)</c>… that does not exist in <paramref name="directory"/>.</summary>
    public static string Unique(string directory, string name)
    {
        string extension = Path.GetExtension(name);
        string stem = name[..^extension.Length];
        string candidate = name;
        for (int n = 2; File.Exists(Path.Combine(directory, candidate)) || Directory.Exists(Path.Combine(directory, candidate)); n++)
        {
            candidate = $"{stem} ({n}){extension}";
        }
        return candidate;
    }
}
