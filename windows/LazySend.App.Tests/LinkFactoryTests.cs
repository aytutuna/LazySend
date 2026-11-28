using System.IO;
using LazySend.App.Services;
using LazySend.Core;

namespace LazySend.App.Tests;

/// <summary>The app's link is put together on the core its settings ask for, and the state follows the core.</summary>
public sealed class LinkFactoryTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "lazysend-factory-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        try
        {
            Directory.Delete(_root, recursive: true);
        }
        catch (IOException)
        {
        }
    }

    private SendPaths Paths(string name) =>
        new(Path.Combine(_root, name, "settings"), Path.Combine(_root, name, "state"), Path.Combine(_root, name, "received"));

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task TheLinkPairsAndMovesTextOnTheCoreTheSettingAsksFor(bool rust)
    {
        if (rust && !LinkFactory.RustBuiltIn) return;
        var certificate = SelfSignedCertificate.Create("test");
        var (host, hostGuest) = LinkFactory.Create(Paths("pc"), certificate, rust, "1.0");
        var (other, guest) = LinkFactory.Create(Paths("other"), certificate, rust, "1.0");
        try
        {
            host.ApprovePairing = (_, _, _) => Task.FromResult(true);
            int port = host.Start(0);
            var offer = host.OpenPairing(["127.0.0.1"]);
            guest.Start();

            var kept = await guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None);
            await guest.SendTextAsync(kept.Id, "through the factory", CancellationToken.None);

            Assert.Equal(port, kept.Port);
            Assert.Equal(other.DesktopId, Assert.Single(host.Devices).Id);
            Assert.Equal("through the factory", Assert.Single(host.History).Text);
            Assert.Equal(rust ? StateMigration.Rust : StateMigration.CSharp, StateMigration.LastMode(Paths("pc")));
        }
        finally
        {
            guest.Dispose();
            hostGuest.Dispose();
            await host.DisposeAsync();
            await other.DisposeAsync();
        }
    }

    [Fact]
    public async Task SwitchingTheCoreCarriesThePairedPhonesAcrossAndBack()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var paths = Paths("pc");
        var certificate = SelfSignedCertificate.Create("test");
        var devices = new PairedDeviceStore(paths.DevicesFile);
        devices.Pair(Protocol.NewId(), "Old phone", "ios", "1.0", DateTimeOffset.UtcNow);

        var (rust, rustGuest) = LinkFactory.Create(paths, certificate, rust: true, "1.0");
        Assert.Equal(devices.DesktopId, rust.DesktopId);
        Assert.Equal("Old phone", Assert.Single(rust.Devices).Name);
        rustGuest.Dispose();
        await rust.DisposeAsync();

        var (back, backGuest) = LinkFactory.Create(paths, certificate, rust: false, "1.0");
        Assert.Equal(devices.DesktopId, back.DesktopId);
        Assert.Equal("Old phone", Assert.Single(back.Devices).Name);
        backGuest.Dispose();
        await back.DisposeAsync();
    }

    [Fact]
    public void TheRustCoreIsOffUnlessTheSettingOrTheVariableSaysOtherwise()
    {
        var settings = new AppSettings(Paths("settings"));
        string? before = Environment.GetEnvironmentVariable(AppSettings.RustLinkVariable);
        try
        {
            Environment.SetEnvironmentVariable(AppSettings.RustLinkVariable, null);
            Assert.False(settings.UseRustLink);
            settings.UseRustLink = true;
            Assert.True(new AppSettings(Paths("settings")).UseRustLink);
            Environment.SetEnvironmentVariable(AppSettings.RustLinkVariable, "0");
            Assert.False(settings.UseRustLink);
            settings.UseRustLink = false;
            Environment.SetEnvironmentVariable(AppSettings.RustLinkVariable, "1");
            Assert.True(settings.UseRustLink);
        }
        finally
        {
            Environment.SetEnvironmentVariable(AppSettings.RustLinkVariable, before);
        }
    }
}
