using System.IO;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using LazySend.Core;

namespace LazySend.App.Services;

/// <summary>
/// A certificate near its end is renewed with the same key, and the host then presents the new one. A certificate made on a new
/// key cannot be taken into use by a host that phones pinned: that is said once, and not tried again until the certificate changes.
/// </summary>
internal sealed class CertificateRenewal(string current, Func<X509Certificate2> latest, Action<X509Certificate2> replace, Action<string> tell)
{
    private string _refused = "";

    public void Check()
    {
        X509Certificate2? certificate = null;
        try
        {
            certificate = latest();
            if (certificate.Thumbprint == current || certificate.Thumbprint == _refused) return;
            replace(certificate);
            current = certificate.Thumbprint;
        }
        catch (CertificateKeyChangedException)
        {
            _refused = certificate!.Thumbprint;
            tell("The phone link got a new key when its certificate was renewed. Phones that were paired have to be paired again.");
        }
        catch (Exception e) when (e is CryptographicException or IOException)
        {
            System.Diagnostics.Trace.TraceWarning($"Could not renew the phone link certificate: {e.Message}");
        }
    }
}
