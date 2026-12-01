using System.Security.Cryptography;
using LazySend.Core;

namespace LazySend.Core.Tests;

public class HostStoreTests
{
    [Fact]
    public void SecretIsKeptProtectedAndSurvivesAReload()
    {
        string path = Path.Combine(Path.GetTempPath(), "lazysend-hosts-" + Guid.NewGuid().ToString("N"), "hosts.json");
        try
        {
            string secret = Protocol.EncodeBase64Url(RandomNumberGenerator.GetBytes(32));
            var store = new HostStore(path);
            store.Add(new GuestHost { Id = Protocol.NewId(), Name = "Mac", Fingerprint = "f", Addresses = ["10.0.0.2"], Port = 52734 }, secret);

            var again = new HostStore(path);
            var host = Assert.Single(again.Hosts);

            Assert.Equal(secret, again.Secret(host.Id));
            Assert.DoesNotContain(secret, File.ReadAllText(path));
        }
        finally
        {
            Directory.Delete(Path.GetDirectoryName(path)!, recursive: true);
        }
    }

    [Fact]
    public void AddressesMergeHelloFirstWithoutDuplicatesScopesOrMoreThanEight()
    {
        var merged = HostStore.MergeAddresses(["10.0.0.9", "not an address", "10.0.0.2"], ["10.0.0.2", "fe80::1%12", "10.0.0.3", "10.0.0.4", "10.0.0.5", "10.0.0.6", "10.0.0.7", "10.0.0.8"]);

        Assert.Equal(["10.0.0.9", "10.0.0.2", "10.0.0.3", "10.0.0.4", "10.0.0.5", "10.0.0.6", "10.0.0.7", "10.0.0.8"], merged);
    }
}

public class PendingSendsTests
{
    [Fact]
    public void AnEntryWithoutASendIdGetsOneWhenLoaded()
    {
        string dir = Path.Combine(Path.GetTempPath(), "lazysend-pending-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "pending.json");
        try
        {
            File.WriteAllText(path, "{\"sends\":[{\"hostId\":\"h\",\"path\":\"C:/a.bin\",\"size\":3,\"modified\":\"2026-01-01T00:00:00+00:00\",\"sha256\":\"ab\"}]}");

            var send = Assert.Single(new PendingSends(path).Sends);

            Assert.True(send.SendId.Length >= 16);
            Assert.Equal(send.SendId, Assert.Single(new PendingSends(path).Sends).SendId);
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }
}
