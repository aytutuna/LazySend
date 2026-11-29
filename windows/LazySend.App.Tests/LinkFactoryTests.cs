using System.IO;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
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
    public async Task APhonePairedOnTheCSharpCoreStillConnectsAfterTheSwitchToRustAndBack()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var certificate = SelfSignedCertificate.Create("test");
        var pc = Paths("pc");
        var (host, hostGuest) = LinkFactory.Create(pc, certificate, rust: false, "1.0");
        var (other, guest) = LinkFactory.Create(Paths("phone"), certificate, rust: false, "1.0");
        try
        {
            host.ApprovePairing = (_, _, _) => Task.FromResult(true);
            host.Start(0);
            var offer = host.OpenPairing(["127.0.0.1"]);
            guest.Start();
            var kept = await guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None);
            await guest.SendTextAsync(kept.Id, "on csharp", CancellationToken.None);
            hostGuest.Dispose();
            await host.DisposeAsync();

            // The same certificate, so the fingerprint the phone pinned is the one the Rust host presents.
            var (rust, rustGuest) = LinkFactory.Create(pc, certificate, rust: true, "1.0");
            rust.Start(kept.Port);
            Assert.Equal(kept.Fingerprint, SpkiFingerprint.Text(rust.OpenPairing(["127.0.0.1"]).Code.FingerprintBytes!));
            await guest.SendTextAsync(kept.Id, "on rust", CancellationToken.None);
            Assert.Equal(["on csharp", "on rust"], rust.History.Select(i => i.Text).Reverse());
            rustGuest.Dispose();
            await rust.DisposeAsync();

            var (back, backGuest) = LinkFactory.Create(pc, certificate, rust: false, "1.0");
            back.Start(kept.Port);
            await guest.SendTextAsync(kept.Id, "on csharp again", CancellationToken.None);
            Assert.Equal(3, back.History.Count);
            backGuest.Dispose();
            await back.DisposeAsync();
        }
        finally
        {
            guest.Dispose();
            await other.DisposeAsync();
        }
    }

    [Fact]
    public async Task APhonePairedOnTheRustCoreStillConnectsOnTheCSharpCore()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var certificate = SelfSignedCertificate.Create("test");
        var pc = Paths("pc");
        var (rust, rustGuest) = LinkFactory.Create(pc, certificate, rust: true, "1.0");
        var (other, guest) = LinkFactory.Create(Paths("phone"), certificate, rust: false, "1.0");
        try
        {
            rust.ApprovePairing = (_, _, _) => Task.FromResult(true);
            rust.Start(0);
            var offer = rust.OpenPairing(["127.0.0.1"]);
            guest.Start();
            var kept = await guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None);
            rustGuest.Dispose();
            await rust.DisposeAsync();

            var (back, backGuest) = LinkFactory.Create(pc, certificate, rust: false, "1.0");
            back.Start(kept.Port);
            await guest.SendTextAsync(kept.Id, "after the way back", CancellationToken.None);
            Assert.Equal(other.DesktopId, Assert.Single(back.Devices).Id);
            Assert.Equal("after the way back", Assert.Single(back.History).Text);
            backGuest.Dispose();
            await back.DisposeAsync();
        }
        finally
        {
            guest.Dispose();
            await other.DisposeAsync();
        }
    }

    private async Task PairANewPhoneAsync(IHostLink host)
    {
        var certificate = SelfSignedCertificate.Create("test");
        var (other, guest) = LinkFactory.Create(Paths("phone-" + Guid.NewGuid().ToString("N")), certificate, rust: false, "1.0");
        try
        {
            host.ApprovePairing = (_, _, _) => Task.FromResult(true);
            host.Start(0);
            var offer = host.OpenPairing(["127.0.0.1"]);
            guest.Start();
            await guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None);
        }
        finally
        {
            guest.Dispose();
            await other.DisposeAsync();
        }
    }

    [Fact]
    public async Task AStateThatCannotBeMovedBackKeepsTheRustCoreRunningAndLosesNothing()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var paths = Paths("pc");
        var certificate = SelfSignedCertificate.Create("test");
        var (first, firstGuest) = LinkFactory.Create(paths, certificate, rust: true, "1.0");
        firstGuest.Dispose();
        await first.DisposeAsync();
        // The mode cannot be written, so every move back stops at its last step.
        Directory.CreateDirectory(paths.LinkModeFile + ".tmp");

        var (host, guest) = LinkFactory.Create(paths, certificate, rust: false, "1.0");
        Assert.IsNotType<CsHostLink>(host);
        await PairANewPhoneAsync(host);
        guest.Dispose();
        await host.DisposeAsync();

        var (again, againGuest) = LinkFactory.Create(paths, certificate, rust: false, "1.0");
        Assert.IsNotType<CsHostLink>(again);
        Assert.Equal(1, again.Devices.Count);
        againGuest.Dispose();
        await again.DisposeAsync();

        Directory.Delete(paths.LinkModeFile + ".tmp");
        var (back, backGuest) = LinkFactory.Create(paths, certificate, rust: false, "1.0");
        Assert.IsType<CsHostLink>(back);
        Assert.Equal(1, back.Devices.Count);
        backGuest.Dispose();
        await back.DisposeAsync();
    }

    [Fact]
    public async Task ATimeNoCalendarHoldsInTheRustStateIsNotACrashOnTheWayBack()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var paths = Paths("pc");
        var certificate = SelfSignedCertificate.Create("test");
        var (first, firstGuest) = LinkFactory.Create(paths, certificate, rust: true, "1.0");
        firstGuest.Dispose();
        await first.DisposeAsync();
        string devices = Path.Combine(paths.RustDirectory, "devices.json");
        string text = File.ReadAllText(devices);
        File.WriteAllText(devices, text.Replace("\"devices\": []", "\"devices\": [{\"id\":\"0123456789abcdef0123456789abcdef\",\"name\":\"Old\",\"paired\":9000000000000000000}]")
                                       .Replace("\"devices\":[]", "\"devices\":[{\"id\":\"0123456789abcdef0123456789abcdef\",\"name\":\"Old\",\"paired\":9000000000000000000}]"));
        Assert.Contains("9000000000000000000", File.ReadAllText(devices));

        var links = LinkFactory.Create(paths, certificate, rust: false, "1.0");

        Assert.IsNotType<CsHostLink>(links.Host);
        Assert.Contains("could not be moved back", links.Notice);
        links.Guest.Dispose();
        await links.Host.DisposeAsync();
    }

    [Fact]
    public async Task WhenNeitherCoreCanStartTheMessageSaysWhereTheFilesAre()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var paths = Paths("pc");
        var certificate = SelfSignedCertificate.Create("test");
        var (first, firstGuest) = LinkFactory.Create(paths, certificate, rust: true, "1.0");
        firstGuest.Dispose();
        await first.DisposeAsync();
        Directory.CreateDirectory(paths.LinkModeFile + ".tmp");
#if RUST_LINK
        var real = LinkFactory.OpenRust;
        LinkFactory.OpenRust = (_, _, _, _, _) => throw new IOException("the library is not there");
        try
        {
            var failure = Assert.Throws<LinkStartException>(() => LinkFactory.Create(paths, certificate, rust: false, "1.0"));

            Assert.Contains("Nothing was lost", failure.Message);
            Assert.Contains(paths.State, failure.Message);
            Assert.Contains(paths.Settings, failure.Message);
        }
        finally
        {
            LinkFactory.OpenRust = real;
        }
#endif
    }

    [Fact]
    public async Task AMissingNativeLibraryFallsBackToTheCSharpCore()
    {
#if RUST_LINK
        var paths = Paths("pc");
        var real = LinkFactory.OpenRust;
        // What the binding throws from its static constructor when lazy_link_ffi.dll is missing or is another architecture's.
        LinkFactory.OpenRust = (_, _, _, _, _) => throw new TypeInitializationException("uniffi.lazy_link_ffi._UniFFILib", new DllNotFoundException("lazy_link_ffi"));
        try
        {
            var links = LinkFactory.Create(paths, SelfSignedCertificate.Create("test"), rust: true, "1.0");

            Assert.IsType<CsHostLink>(links.Host);
            Assert.Contains("could not start", links.Notice);
            links.Guest.Dispose();
            await links.Host.DisposeAsync();
        }
        finally
        {
            LinkFactory.OpenRust = real;
        }
#else
        await Task.CompletedTask;
#endif
    }

    private const string ProbeVariable = "LAZYSEND_PROBE_NO_LIBRARY";

    /// <summary>A copy of the tests without lazy_link_ffi.dll runs this same test, so the exception is the one the real binding throws.</summary>
    [Fact]
    public async Task TheRealBindingWithoutItsLibraryFallsBackToTheCSharpCore()
    {
        if (!LinkFactory.RustBuiltIn) return;
        if (Environment.GetEnvironmentVariable(ProbeVariable) == "1")
        {
            var (host, guest) = LinkFactory.Create(Paths("pc"), SelfSignedCertificate.Create("test"), rust: true, "1.0");
            Assert.IsType<CsHostLink>(host);
            guest.Dispose();
            await host.DisposeAsync();
            return;
        }
        string copy = Path.Combine(_root, "without-library");
        Directory.CreateDirectory(copy);
        foreach (string file in Directory.EnumerateFiles(AppContext.BaseDirectory, "*", SearchOption.AllDirectories))
        {
            string target = Path.Combine(copy, Path.GetRelativePath(AppContext.BaseDirectory, file));
            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            File.Copy(file, target);
        }
        File.Delete(Path.Combine(copy, "lazy_link_ffi.dll"));
        var start = new System.Diagnostics.ProcessStartInfo("dotnet") { RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (string argument in new[] { "test", Path.Combine(copy, "LazySend.App.Tests.dll"), "--filter", "FullyQualifiedName~TheRealBindingWithoutItsLibrary" }) start.ArgumentList.Add(argument);
        start.Environment[ProbeVariable] = "1";
        using var child = System.Diagnostics.Process.Start(start)!;
        var output = child.StandardOutput.ReadToEndAsync();
        var errors = child.StandardError.ReadToEndAsync();
        Assert.True(child.WaitForExit(TimeSpan.FromMinutes(2)), "the copy of the tests did not finish");
        Assert.True(child.ExitCode == 0, await output + await errors);
        Assert.Contains("Passed!", await output);
    }

    private static X509Certificate2 NewCertificate()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        return new CertificateRequest("CN=renewal", key, HashAlgorithmName.SHA256)
            .CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(30));
    }

    [Fact]
    public void ACertificateOnANewKeyIsSaidOnceAndNotTriedAgainUntilItChanges()
    {
        var first = NewCertificate();
        var second = NewCertificate();
        var third = NewCertificate();
        var latest = first;
        int tries = 0;
        var told = new List<string>();
        var renewal = new CertificateRenewal(first.Thumbprint, () => latest, _ =>
        {
            tries++;
            throw new CertificateKeyChangedException();
        }, told.Add);

        renewal.Check();
        Assert.Equal(0, tries);
        latest = second;
        renewal.Check();
        renewal.Check();
        renewal.Check();

        Assert.Equal(1, tries);
        Assert.Contains("paired again", Assert.Single(told));
        latest = third;
        renewal.Check();
        Assert.Equal(2, tries);
        Assert.Equal(2, told.Count);
    }

    [Fact]
    public void ARenewedCertificateIsTakenIntoUseOnceAndTheNextCheckLeavesItAlone()
    {
        var first = NewCertificate();
        var renewed = NewCertificate();
        var taken = new List<string>();
        var latest = first;
        var renewal = new CertificateRenewal(first.Thumbprint, () => latest, c => taken.Add(c.Thumbprint), _ => Assert.Fail("nothing to tell"));

        latest = renewed;
        renewal.Check();
        renewal.Check();

        Assert.Equal([renewed.Thumbprint], taken);
    }

    [Fact]
    public async Task ACoreThatStartsAsAskedHasNothingToReport()
    {
        var links = LinkFactory.Create(Paths("pc"), SelfSignedCertificate.Create("test"), rust: false, "1.0");

        Assert.Null(links.Notice);
        links.Guest.Dispose();
        await links.Host.DisposeAsync();
    }

    [Fact]
    public void TheErrorLogStartsOverWhenItHasGrownPastItsLimit()
    {
        var paths = Paths("pc");
        Directory.CreateDirectory(paths.State);
        string log = Path.Combine(paths.State, "errors.txt");
        File.WriteAllText(log, new string('x', (int)LinkFactory.MaxLogBytes + 1));

        LinkFactory.Log(paths, "Something failed", new IOException("the disk said no"));

        var text = File.ReadAllText(log);
        Assert.Contains("the disk said no", text);
        Assert.True(text.Length < 4096);
    }

    [Fact]
    public async Task TheRustHostIsClosedFromAThreadWhoseContextIsNeverPumped()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var (host, guest) = LinkFactory.Create(Paths("pc"), SelfSignedCertificate.Create("test"), rust: true, "1.0");
        host.Start(0);
        guest.Dispose();
        bool done = false;
        var thread = new Thread(() =>
        {
            SynchronizationContext.SetSynchronizationContext(new NeverPumped());
            done = host.DisposeAsync().AsTask().Wait(TimeSpan.FromSeconds(10));
        });
        thread.Start();
        thread.Join();
        await Task.CompletedTask;
        Assert.True(done);
    }

    private sealed class NeverPumped : SynchronizationContext
    {
        public override void Post(SendOrPostCallback d, object? state)
        {
        }
    }

    [Fact]
    public async Task ARustCoreThatCannotStartFallsBackToTheCSharpOne()
    {
        if (!LinkFactory.RustBuiltIn) return;
        var paths = Paths("pc");
        // The Rust core cannot make its folder: something else is where it goes.
        Directory.CreateDirectory(paths.State);
        File.WriteAllText(paths.RustDirectory, "in the way");

        var (host, guest) = LinkFactory.Create(paths, SelfSignedCertificate.Create("test"), rust: true, "1.0");

        Assert.IsType<CsHostLink>(host);
        Assert.Contains("could not start", File.ReadAllText(Path.Combine(paths.State, "errors.txt")));
        guest.Dispose();
        await host.DisposeAsync();
    }

#if DEBUG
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
#endif
}
