using System.IO;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using LazySend.App.Services;
using LazySend.Core;

namespace LazySend.App.Tests;

/// <summary>The app's link is put together on the Rust core, over the state an earlier build kept, and tells the person when it cannot start.</summary>
public sealed class LinkStartTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "lazysend-start-" + Guid.NewGuid().ToString("N"));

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

    [Fact]
    public async Task TheLinkPairsAndMovesText()
    {
        var certificate = SelfSignedCertificate.Create("test");
        var (host, hostGuest) = LinkStart.Create(Paths("pc"), certificate, "1.0");
        var (other, guest) = LinkStart.Create(Paths("other"), certificate, "1.0");
        try
        {
            host.ApprovePairing = (_, _, _) => Task.FromResult(true);
            int port = host.Start(0);
            var offer = host.OpenPairing(["127.0.0.1"]);
            guest.Start();

            var kept = await guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None);
            await guest.SendTextAsync(kept.Id, "through the start", CancellationToken.None);

            Assert.Equal(port, kept.Port);
            Assert.Equal(other.DesktopId, Assert.Single(host.Devices).Id);
            Assert.Equal("through the start", Assert.Single(host.History).Text);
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
    public async Task APhoneAnEarlierBuildPairedIsStillPairedAndKeepsItsDesktopId()
    {
        var paths = Paths("pc");
        Directory.CreateDirectory(paths.Settings);
        string desktop = Protocol.NewId();
        File.WriteAllText(paths.DevicesFile, $$"""{"desktopId":"{{desktop}}","devices":[{"id":"{{Protocol.NewId()}}","name":"Old phone","platform":"ios","appVersion":"1.0","secretHash":"{{new string('a', 64)}}","paired":"2026-11-20T08:30:15+00:00"}]}""");

        var (host, guest) = LinkStart.Create(paths, SelfSignedCertificate.Create("test"), "1.0");

        Assert.Equal(desktop, host.DesktopId);
        Assert.Equal("Old phone", Assert.Single(host.Devices).Name);
        guest.Dispose();
        await host.DisposeAsync();
    }

    [Fact]
    public void ALinkThatCannotStartSaysWhatFailedAndWhereTheFilesAre()
    {
        var paths = Paths("pc");
        var real = LinkStart.Open;
        LinkStart.Open = (_, _, _, _, _) => throw new IOException("the library is not there");
        try
        {
            var failure = Assert.Throws<LinkStartException>(() => LinkStart.Create(paths, SelfSignedCertificate.Create("test"), "1.0"));

            Assert.Contains("the library is not there", failure.Message);
            Assert.Contains("Nothing was lost", failure.Message);
            Assert.Contains(paths.State, failure.Message);
            Assert.Contains(paths.Settings, failure.Message);
            Assert.Contains("could not start", File.ReadAllText(Path.Combine(paths.State, "errors.txt")));
        }
        finally
        {
            LinkStart.Open = real;
        }
    }

    [Fact]
    public void ARefusalFromTheLinkAtStartIsReportedLikeAnyOtherFailureToStart()
    {
        var real = LinkStart.Open;
        LinkStart.Open = (_, _, _, _, _) => throw new LinkException(0, "keyUnreadable", "The key cannot be read.");
        try
        {
            var failure = Assert.Throws<LinkStartException>(() => LinkStart.Create(Paths("pc"), SelfSignedCertificate.Create("test"), "1.0"));

            Assert.Contains("The key cannot be read.", failure.Message);
        }
        finally
        {
            LinkStart.Open = real;
        }
    }

    [Fact]
    public void AStateFolderThatCannotBeMadeIsReportedNotThrownRaw()
    {
        var paths = Paths("pc");
        Directory.CreateDirectory(paths.State);
        File.WriteAllText(paths.RustDirectory, "in the way");

        Assert.Throws<LinkStartException>(() => LinkStart.Create(paths, SelfSignedCertificate.Create("test"), "1.0"));
    }

    private const string ProbeVariable = "LAZYSEND_PROBE_NO_LIBRARY";

    /// <summary>A copy of the tests without lazy_link_ffi.dll runs this same test, so the exception is the one the real binding throws.</summary>
    [Fact]
    public async Task TheRealBindingWithoutItsLibraryIsReportedAsALinkThatCannotStart()
    {
        if (Environment.GetEnvironmentVariable(ProbeVariable) == "1")
        {
            Assert.Throws<LinkStartException>(() => LinkStart.Create(Paths("pc"), SelfSignedCertificate.Create("test"), "1.0"));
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

    [Fact]
    public async Task TheHostIsClosedFromAThreadWhoseContextIsNeverPumped()
    {
        var (host, guest) = LinkStart.Create(Paths("pc"), SelfSignedCertificate.Create("test"), "1.0");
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
    public void TheErrorLogStartsOverWhenItHasGrownPastItsLimit()
    {
        var paths = Paths("pc");
        Directory.CreateDirectory(paths.State);
        string log = Path.Combine(paths.State, "errors.txt");
        File.WriteAllText(log, new string('x', (int)LinkStart.MaxLogBytes + 1));

        LinkStart.Log(paths, "Something failed", new IOException("the disk said no"));

        var text = File.ReadAllText(log);
        Assert.Contains("the disk said no", text);
        Assert.True(text.Length < 4096);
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
}
