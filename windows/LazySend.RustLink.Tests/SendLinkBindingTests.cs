using uniffi.lazy_link_ffi;

namespace LazySend.RustLink.Tests;

/// <summary>
/// The Send link through the generated C# binding. Its calls are awaited on .NET's own threads,
/// where no Tokio reactor runs: an export that does not name its runtime panics here with "no reactor running".
/// </summary>
public class SendLinkBindingTests
{
    private sealed class Platform : SendPlatform
    {
        public ulong FreeBytes(string path) => ulong.MaxValue;
        public int LocalOffsetSeconds(long atMs) => 0;
        public string[] Addresses() => ["127.0.0.1"];
        public bool AllowPeer(string address, string local) => true;
    }

    private sealed class Events : SendHostEvents
    {
        public readonly List<string> Texts = [];
        public readonly List<string> Asked = [];
        public int Settled;

        public Task<bool> ApprovePairing(string guestId, string guestName, string platform, string matchCode)
        {
            Asked.Add(guestName);
            return Task.FromResult(true);
        }

        public void DevicePaired(SendDevice device) { }
        public void DeviceRemoved(SendDevice device) { }
        public void TextReceived(SendReceivedText item) => Texts.Add(item.Text ?? item.Url ?? "");
        public void FileReceived(SendReceivedFile file) { }
        public void ApprovalSettled(string guestId) => Interlocked.Increment(ref Settled);
    }

    private sealed class Sink : SendCollectSink
    {
        public readonly List<SendCollectedItem> Items = [];
        public readonly List<string> Reasons = [];
        public void Item(SendCollectedItem item) => Items.Add(item);
        public void Failed(string id, string reason) => Reasons.Add(reason);
    }

    [Fact]
    public async Task AHostPairsAGuestAndTakesItsTextThroughTheBinding()
    {
        string dir = Path.Combine(Path.GetTempPath(), "lazysend-binding-" + Guid.NewGuid().ToString("N"));
        var events = new Events();
        var host = await SendHost.Open(new SendHostSettings(Path.Combine(dir, "state"), Path.Combine(dir, "received"), "Binding PC"),
                                       SendIdentity.Generate("binding"), new Platform(), events);
        try
        {
            await host.Start(0);
            var offer = host.OpenPairing(["127.0.0.1"]);
            var guest = new SendGuestInfo(Guid.NewGuid().ToString("N"), "Binding Guest", "windows", "1.0");
            var record = await LazyLinkFfiMethods.SendPairWithLink(guest, offer.Link);
            Assert.Single(host.Devices());
            using var session = new SendSession(record, guest.Id);
            await session.SendText("through the binding", false);
            Assert.Equal(["through the binding"], events.Texts);
            Assert.True(events.Settled >= 1);

            host.QueueText(guest.Id, "and back", false);
            var sink = new Sink();
            using var collector = new SendCollector(record, guest.Id, Path.Combine(dir, "got"), Path.Combine(dir, "index"), new Platform());
            Assert.False(await collector.Collect(0, sink));
            var received = Assert.Single(sink.Items);
            Assert.Equal("and back", received.Text);
            Assert.False(string.IsNullOrEmpty(received.Id));

            // A refusal carries its sentence as Reason and the host's code.
            host.ClosePairing();
            var refused = await Assert.ThrowsAsync<SendFailure.Refused>(() => LazyLinkFfiMethods.SendPairWithLink(guest, offer.Link));
            Assert.Equal("pairingClosed", refused.code);
            Assert.False(string.IsNullOrEmpty(refused.reason));
            Assert.False(string.IsNullOrEmpty(refused.Message));
        }
        finally
        {
            await host.Stop();
            try
            {
                Directory.Delete(dir, recursive: true);
            }
            catch (IOException)
            {
            }
        }
    }
}
