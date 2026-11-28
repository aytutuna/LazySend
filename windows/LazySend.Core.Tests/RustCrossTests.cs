using System.Diagnostics;
using System.Net.Http.Headers;
using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using LazySend.Core;

namespace LazySend.Core.Tests;

/// <summary>
/// The C# core against the Rust one in both directions. LAZY_CROSS_CLI names the Rust cross example
/// (cargo build -p lazy-send-link --example cross in LazyKit/rust); without it these tests do nothing,
/// and with LAZY_CROSS_REQUIRED=1 they fail instead. LazySend's own CI leaves it unset on purpose: it has no Rust
/// build of the example. LazyKit's send-link-cross workflow builds it and sets LAZY_CROSS_REQUIRED=1, which is
/// where these tests are enforced.
/// </summary>
[Trait("Category", "Cross")]
public class RustCrossTests
{
    private const string TakenText = "2026-03-15T10:20:30Z";
    private static readonly DateTimeOffset Taken = DateTimeOffset.Parse(TakenText);

    private static string? Cli()
    {
        string? path = Environment.GetEnvironmentVariable("LAZY_CROSS_CLI");
        if (!string.IsNullOrEmpty(path)) return path;
        if (Environment.GetEnvironmentVariable("LAZY_CROSS_REQUIRED") == "1") throw new InvalidOperationException("LAZY_CROSS_CLI is not set.");
        return null;
    }

    private static byte[] Pattern(long length)
    {
        var data = new byte[length];
        for (long i = 0; i < length; i++) data[i] = (byte)(i % 251);
        return data;
    }

    private static string Sha(string path) => Convert.ToHexStringLower(SHA256.HashData(File.ReadAllBytes(path)));

    private static string NewDirectory()
    {
        string dir = Path.Combine(Path.GetTempPath(), "lazysend-cross-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        return dir;
    }

    /// <summary>The Rust example as a child process whose stdout lines are JSON events.</summary>
    private sealed class Rust : IDisposable
    {
        private readonly Process _process;
        private readonly List<JsonElement> _events = [];
        private readonly StringBuilder _errors = new();
        private readonly object _gate = new();

        public Rust(string cli, string mode, params string[] args)
        {
            var start = new ProcessStartInfo(cli) { RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
            start.ArgumentList.Add(mode);
            foreach (string arg in args) start.ArgumentList.Add(arg);
            _process = Process.Start(start)!;
            _process.OutputDataReceived += (_, e) =>
            {
                if (e.Data is not { Length: > 0 } line) return;
                try
                {
                    var doc = JsonDocument.Parse(line).RootElement.Clone();
                    lock (_gate) _events.Add(doc);
                }
                catch (JsonException)
                {
                    Trace.WriteLine("rust: " + line);
                }
            };
            _process.ErrorDataReceived += (_, e) =>
            {
                lock (_gate) _errors.AppendLine(e.Data);
            };
            _process.BeginOutputReadLine();
            _process.BeginErrorReadLine();
        }

        private string Errors
        {
            get
            {
                lock (_gate) return _errors.ToString();
            }
        }

        public void Send(string line)
        {
            _process.StandardInput.WriteLine(line);
            _process.StandardInput.Flush();
        }

        public async Task<JsonElement> WaitAsync(string name, int seconds = 120, Func<JsonElement, bool>? where = null)
        {
            var deadline = DateTime.UtcNow.AddSeconds(seconds);
            while (DateTime.UtcNow < deadline)
            {
                lock (_gate)
                {
                    foreach (var e in _events)
                    {
                        if (e.GetProperty("event").GetString() == name && (where is null || where(e))) return e;
                    }
                }
                if (_process.HasExited && _process.ExitCode != 0) throw new InvalidOperationException($"The Rust process exited with {_process.ExitCode}.{Environment.NewLine}{Errors}");
                await Task.Delay(20);
            }
            throw new TimeoutException($"No '{name}' event from Rust.");
        }

        public List<JsonElement> All(string name)
        {
            lock (_gate) return [.. _events.Where(e => e.GetProperty("event").GetString() == name)];
        }

        public async Task<JsonElement> FinishAsync(string name = "result", int seconds = 180)
        {
            var result = await WaitAsync(name, seconds);
            _process.WaitForExit(10_000);
            return result;
        }

        public void Dispose()
        {
            try
            {
                if (!_process.HasExited)
                {
                    Send("quit");
                    if (!_process.WaitForExit(5000)) _process.Kill(true);
                }
            }
            catch (Exception e) when (e is InvalidOperationException or IOException)
            {
                // Already gone.
            }
            _process.Dispose();
        }
    }

    [Fact]
    public async Task ARustGuestPairsByLinkAndSendsEverythingToTheCSharpHost()
    {
        if (Cli() is not { } cli) return;
        await using var h = new Harness();
        string work = NewDirectory();
        string guestId = Protocol.NewId();
        string big = Path.Combine(work, "big.bin");
        File.WriteAllBytes(big, Pattern(50L * 1024 * 1024));
        string gallery = Directory.CreateDirectory(Path.Combine(work, "gallery")).FullName;
        for (int i = 0; i < 3; i++) File.WriteAllBytes(Path.Combine(gallery, $"IMG_{i}.jpg"), Pattern(5000 + i));

        // What waits on the C# host for the Rust guest: a text, a link, a file and two gallery files.
        string hostFile = Path.Combine(work, "from-host.bin");
        File.WriteAllBytes(hostFile, Pattern(300_000));
        string hostPhoto = Path.Combine(work, "HOST_1.jpg");
        File.WriteAllBytes(hostPhoto, Pattern(40_000));
        h.Service.Outbox.QueueText(guestId, "from the C# host", clip: true);
        h.Service.Outbox.QueueLink(guestId, "https://example.com/from-host");
        h.Service.Outbox.QueueFile(guestId, hostFile);
        h.Service.Outbox.QueueFile(guestId, hostPhoto, "image/jpeg", "host-asset-1", Taken);

        string approvedMatch = "";
        h.Service.Router.ApprovePairing = (_, match, _) =>
        {
            approvedMatch = match;
            return Task.FromResult(true);
        };
        var uri = h.Service.OpenPairing(["127.0.0.1"]);
        using var rust = new Rust(cli, "guest", $"uri={uri.Format()}", $"port={h.Port}", $"id={guestId}", "name=Rust Guest", $"dir={Path.Combine(work, "guest")}",
                                  "text=hello from rust", "clip=1", $"file={big}", "cut=20000000", "repeatfile=1", $"gallery={gallery}", $"taken={TakenText}", "collect=1");
        var result = (await rust.FinishAsync()).GetProperty("result");

        // Pairing: the host asked its user and knows the guest by id and name.
        Assert.NotEqual("", approvedMatch);
        var device = Assert.Single(h.Service.Devices.Devices);
        Assert.Equal((guestId, "Rust Guest", "Windows"), (device.Id, device.Name, PairedDeviceStore.KnownPlatform(device.Platform)));
        Assert.Equal(h.Service.Devices.DesktopId, result.GetProperty("hostId").GetString());
        Assert.Equal(SpkiFingerprint.Text(h.Service.Fingerprint), result.GetProperty("fingerprint").GetString());

        // Text, a link and a clip flag; the same send id twice is one item.
        var items = h.Service.History.Items;
        Assert.Contains(items, i => i.Kind == "text" && i.Text == "hello from rust" && i.Clip == true);
        Assert.Contains(items, i => i.Kind == "link" && i.Url == "https://example.com/rust");
        Assert.Single(items, i => i.Text == "sent twice");
        Assert.True(result.GetProperty("repeat").GetProperty("sameId").GetBoolean());

        // The 50 MB file: the connection was cut part of the way and the upload went on from the host's offset.
        Assert.True(result.GetProperty("cut").GetBoolean());
        Assert.True(result.GetProperty("file").GetProperty("done").GetBoolean());
        // About 50 MB crossed the wire in all, so the file went on from the host's offset instead of starting over.
        Assert.InRange(result.GetProperty("proxyBytes").GetInt64(), 52_428_800, 56_000_000);
        string landed = Path.Combine(h.ReceivedRoot, "Rust Guest", "big.bin");
        Assert.Equal(Sha(big), Sha(landed));
        Assert.True(result.GetProperty("repeatFile").GetProperty("sameId").GetBoolean());
        Assert.Single(Directory.GetFiles(Path.Combine(h.ReceivedRoot, "Rust Guest"), "small*.bin"));

        // The gallery: filed by month, dated from taken, and a second run sends nothing.
        var month = Path.Combine(h.ReceivedRoot, "Rust Guest", "Gallery", "2026-03");
        Assert.Equal(3, Directory.GetFiles(month).Length);
        Assert.Equal(Taken.UtcDateTime, File.GetLastWriteTimeUtc(Path.Combine(month, "IMG_0.jpg")));
        var g = result.GetProperty("gallery");
        Assert.Equal((3, 3, 0), (g.GetProperty("sent").GetInt32(), g.GetProperty("again").GetInt32(), g.GetProperty("sentAgain").GetInt32()));
        Assert.True(h.Service.Gallery.Contains(guestId, "g-IMG_1.jpg"));

        // The outbox: everything arrived, the gallery file in its month with its time, and the host's queue is empty.
        var got = result.GetProperty("collected").EnumerateArray().ToList();
        Assert.Equal(4, got.Count);
        Assert.Contains(got, e => e.GetProperty("kind").GetString() == "text" && e.GetProperty("text").GetString() == "from the C# host" && e.GetProperty("clip").GetBoolean());
        var photo = got.Single(e => e.TryGetProperty("sourceId", out var source) && source.ValueKind == JsonValueKind.String);
        Assert.Contains(Path.Combine("Gallery", "2026-03"), photo.GetProperty("path").GetString());
        Assert.Equal(Sha(hostPhoto), Sha(photo.GetProperty("path").GetString()!));
        Assert.Equal(Taken.UtcDateTime, File.GetLastWriteTimeUtc(photo.GetProperty("path").GetString()!));
        Assert.Empty(h.Service.Outbox.Pending(guestId));
    }

    [Fact]
    public async Task ARustGuestPairsByShortCodeAndBothScreensShowTheSameDigits()
    {
        if (Cli() is not { } cli) return;
        await using var h = new Harness();
        string work = NewDirectory();
        string hostSaw = "";
        h.Service.Router.ApprovePairing = (_, match, _) =>
        {
            hostSaw = match;
            return Task.FromResult(true);
        };
        h.Service.OpenPairing(["127.0.0.1"]);
        string code = h.Service.Pairing!.ShortCodeText;
        using var rust = new Rust(cli, "guest", $"code={code.ToLowerInvariant()}", $"port={h.Port}", "name=Rust Phone", $"dir={work}", "text=by code");
        await rust.FinishAsync();
        string guestSaw = (await rust.WaitAsync("match")).GetProperty("match").GetString()!;
        Assert.Equal(hostSaw, guestSaw);
        Assert.Equal(SpkiFingerprint.MatchCode(h.Service.Fingerprint, PairingSession.NormalizeShortCode(code)!), guestSaw);
        Assert.Contains(h.Service.History.Items, i => i.Text == "by code");
    }

    [Fact]
    public async Task ACSharpGuestPairsWithARustHostAndSendsEverything()
    {
        if (Cli() is not { } cli) return;
        string work = NewDirectory();
        using var rust = new Rust(cli, "host", $"dir={Path.Combine(work, "host")}", "name=Rust PC", "cut=20000000");
        var ready = await rust.WaitAsync("ready");
        int proxy = ready.GetProperty("proxyPort").GetInt32();
        string receiveRoot = ready.GetProperty("receiveRoot").GetString()!;
        var link = PairingUri.Parse(ready.GetProperty("uri").GetString()!) with { Port = proxy };

        var paths = new SendPaths(Path.Combine(work, "gs"), Path.Combine(work, "gstate"), Path.Combine(work, "greceived"));
        var hosts = new HostStore(Path.Combine(paths.Settings, "hosts.json"));
        string guestId = Protocol.NewId();
        using var guest = new GuestService(hosts, new ReceivedHistory(paths.HistoryFile), new SendSettings(paths), new PendingSends(paths.PendingFile),
                                           guestId, "CSharp Guest", "1.0");
        string? guestSaw = null;
        var host = await guest.PairWithLinkAsync(link, match => guestSaw = match, CancellationToken.None);
        var approval = await rust.WaitAsync("approval");
        Assert.Equal(approval.GetProperty("match").GetString(), guestSaw);
        Assert.Equal(ready.GetProperty("checkCode").GetString(), guestSaw);
        Assert.Equal(ready.GetProperty("desktopId").GetString(), host.Id);
        Assert.Equal("Rust PC", host.Name);
        await rust.WaitAsync("paired", where: e => e.GetProperty("id").GetString() == guestId);

        await guest.SendTextAsync(host.Id, "hello from csharp", CancellationToken.None, clip: true);
        await guest.SendLinkAsync(host.Id, "https://example.com/csharp", CancellationToken.None);
        var text = await rust.WaitAsync("text", where: e => e.GetProperty("text").ValueKind == JsonValueKind.String && e.GetProperty("text").GetString() == "hello from csharp");
        Assert.True(text.GetProperty("clip").GetBoolean());
        Assert.Equal(22, text.GetProperty("sendId").GetString()!.Length);
        await rust.WaitAsync("text", where: e => e.GetProperty("url").ValueKind == JsonValueKind.String && e.GetProperty("url").GetString() == "https://example.com/csharp");

        // A send id repeated by the same guest is one item on the host.
        using var client = await guest.Connector.ConnectAsync(host.Id, CancellationToken.None);
        var request = new ItemRequest(ItemKind.Text, Text: "sent twice", SendId: "csharp-cross-send-id-1");
        var first = await client.PostItemAsync(request);
        var again = await client.PostItemAsync(request);
        Assert.Equal(first.Id, again.Id);
        Assert.True(again.Done);
        Assert.Single(rust.All("text"), e => e.GetProperty("text").GetString() == "sent twice");

        // 50 MB through a proxy that cuts the connection part of the way; the send goes on from the host's offset.
        string big = Path.Combine(work, "big.bin");
        File.WriteAllBytes(big, Pattern(50L * 1024 * 1024));
        await guest.SendFileAsync(host.Id, big, null, CancellationToken.None);
        var landed = await rust.WaitAsync("file", where: e => e.GetProperty("path").GetString()!.EndsWith("big.bin"));
        Assert.Equal(Sha(big), Sha(landed.GetProperty("path").GetString()!));
        Assert.Equal(Path.Combine(receiveRoot, "CSharp Guest"), Path.GetDirectoryName(landed.GetProperty("path").GetString()));

        // A gallery: the check, the upload with a source id, the check again.
        var pin = Protocol.DecodeBase64Url(host.Fingerprint)!;
        string secret = hosts.Secret(host.Id)!;
        var ids = Enumerable.Range(0, 3).Select(i => $"csharp-asset-{i}").ToList();
        Assert.Equal(ids, await GalleryCheckAsync(link.Port, pin, guestId, secret, ids));
        foreach (string id in ids)
        {
            string photo = Path.Combine(work, id + ".jpg");
            File.WriteAllBytes(photo, Pattern(4000 + id.Length));
            var state = await client.PostItemAsync(new ItemRequest(ItemKind.File, Name: id + ".jpg", Size: new FileInfo(photo).Length, Modified: Taken,
                                                                   SourceId: id, Sha256: Sha(photo), SendId: Protocol.NewSendId()));
            Assert.False(state.Done);
            using var chunk = new LinkClient("127.0.0.1", link.Port, pin, new Credentials(guestId, secret));
            Assert.True((await chunk.PutChunkAsync(state.Id, 0, File.ReadAllBytes(photo))).Done);
        }
        Assert.Empty(await GalleryCheckAsync(link.Port, pin, guestId, secret, ids));
        var filed = Path.Combine(receiveRoot, "CSharp Guest", "Gallery", "2026-03");
        Assert.Equal(3, Directory.GetFiles(filed).Length);
        Assert.Equal(Taken.UtcDateTime, File.GetLastWriteTimeUtc(Directory.GetFiles(filed)[0]));
        var duplicate = await client.PostItemAsync(new ItemRequest(ItemKind.File, Name: "again.jpg", Size: 10, SourceId: ids[0]));
        Assert.True(duplicate.Duplicate);

        // The host's outbox, collected by the C# receiver: text, a link, a file, a gallery file with its taken time.
        string hostFile = Path.Combine(work, "from-rust.bin");
        File.WriteAllBytes(hostFile, Pattern(250_000));
        string hostPhoto = Path.Combine(work, "RUST_1.jpg");
        File.WriteAllBytes(hostPhoto, Pattern(30_000));
        rust.Send($"cliptext {guestId} from the rust host");
        rust.Send($"link {guestId} https://example.com/from-rust");
        rust.Send($"file {guestId} {hostFile}");
        rust.Send($"gallery {guestId} {hostPhoto} rust-asset-1 {TakenText}");
        for (int i = 0; i < 4; i++) await rust.WaitAsync("queued", seconds: 30, where: _ => rust.All("queued").Count >= i + 1);
        var receivedFiles = new List<ReceivedFile>();
        guest.Receiver.FileReceived += (_, f) => receivedFiles.Add(f);
        Assert.Equal(4, await guest.Receiver.CollectAsync(client, host.Id, 0, CancellationToken.None));
        Assert.Equal(2, receivedFiles.Count);
        Assert.Equal(Sha(hostFile), Sha(receivedFiles.Single(f => f.SourceId is null).Path));
        var photoReceived = receivedFiles.Single(f => f.SourceId == "rust-asset-1");
        Assert.Contains(Path.Combine("Gallery", "2026-03"), photoReceived.Path);
        Assert.Equal(Taken.UtcDateTime, File.GetLastWriteTimeUtc(photoReceived.Path));
        Assert.Equal(Sha(hostPhoto), Sha(photoReceived.Path));
        var history = new ReceivedHistory(paths.HistoryFile).Items;
        Assert.Contains(history, i => i.Text == "from the rust host" && i.Clip == true);
        Assert.Contains(history, i => i.Url == "https://example.com/from-rust");
        Assert.Equal(0, await guest.Receiver.CollectAsync(client, host.Id, 0, CancellationToken.None));

        // The proxy cut a connection during the file and the whole send still crossed the wire only once.
        rust.Send("quit");
        var proxied = await rust.WaitAsync("cut");
        Assert.True(proxied.GetProperty("cut").GetBoolean());
        Assert.InRange(proxied.GetProperty("bytes").GetInt64(), 52_428_800, 56_000_000);
    }

    [Fact]
    public async Task ACSharpGuestPairsWithARustHostByShortCode()
    {
        if (Cli() is not { } cli) return;
        string work = NewDirectory();
        using var rust = new Rust(cli, "host", $"dir={Path.Combine(work, "host")}", "name=Rust PC");
        var ready = await rust.WaitAsync("ready");
        var paths = new SendPaths(Path.Combine(work, "gs"), Path.Combine(work, "gstate"), Path.Combine(work, "greceived"));
        var hosts = new HostStore(Path.Combine(paths.Settings, "hosts.json"));
        using var guest = new GuestService(hosts, new ReceivedHistory(paths.HistoryFile), new SendSettings(paths), new PendingSends(paths.PendingFile),
                                           Protocol.NewId(), "CSharp Phone", "1.0");
        var nearby = new NearbyHost(ready.GetProperty("desktopId").GetString()!, "Rust PC", ["127.0.0.1"], ready.GetProperty("port").GetInt32());
        string? shown = null;
        var host = await guest.PairWithCodeAsync(nearby, ready.GetProperty("shortCode").GetString()!.ToLowerInvariant(), match =>
        {
            shown = match;
            return Task.FromResult(true);
        }, CancellationToken.None);
        Assert.Equal(ready.GetProperty("matchCode").GetString(), shown);
        Assert.Equal((await rust.WaitAsync("approval")).GetProperty("match").GetString(), shown);
        Assert.Equal(ready.GetProperty("fingerprint").GetString(), host.Fingerprint);

        // A wrong key is refused: a guest pinned to another key never gets as far as sending.
        var wrong = new LinkClient("127.0.0.1", nearby.Port, new byte[32], null);
        await Assert.ThrowsAnyAsync<IOException>(() => wrong.HealthAsync());
    }

    private static async Task<List<string>> GalleryCheckAsync(int port, byte[] pin, string guestId, string secret, List<string> ids)
    {
        using var http = new HttpClient(new SocketsHttpHandler
        {
            SslOptions = new SslClientAuthenticationOptions
            {
                RemoteCertificateValidationCallback = (_, cert, _, _) =>
                    cert is not null && SpkiFingerprint.Matches(SpkiFingerprint.Of(X509CertificateLoader.LoadCertificate(cert.GetRawCertData())), pin),
            },
        });
        var request = new HttpRequestMessage(HttpMethod.Post, $"https://127.0.0.1:{port}{Protocol.GalleryCheckPath}")
        {
            Content = new StringContent(Protocol.ToJson(new GalleryCheckRequest(ids)), Encoding.UTF8, "application/json"),
        };
        request.Headers.Add(Protocol.DeviceIdHeader, guestId);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", secret);
        using var response = await http.SendAsync(request);
        response.EnsureSuccessStatusCode();
        return Protocol.FromJson<GalleryCheckResponse>(await response.Content.ReadAsByteArrayAsync())!.Missing;
    }
}
