using System.IO;
using LazySend.Core;
using Microsoft.Win32;
using Windows.ApplicationModel;

namespace LazySend.App.Services;

public sealed class AppSettingsFile
{
    public bool CopyReceivedText { get; set; }
    public bool UseRustLink { get; set; }
}

public sealed class AppSettings(SendPaths paths)
{
    /// <summary>Set to 1 or 0 to run the Rust link core or the C# one whatever the saved setting says (tests and CI).</summary>
    public const string RustLinkVariable = "LAZYSEND_RUST_LINK";

    private readonly string _path = Path.Combine(paths.Settings, "app.json");
    private readonly AppSettingsFile _file = JsonFile.Load<AppSettingsFile>(Path.Combine(paths.Settings, "app.json"));

    /// <summary>
    /// Whether the link runs on the Rust core. Only a debug build can ask for it; an installed build always runs the C# core
    /// until the Rust one becomes the default. Read at start, so a change takes effect on the next start.
    /// </summary>
    public bool UseRustLink
    {
#if DEBUG
        get => Environment.GetEnvironmentVariable(RustLinkVariable) switch
        {
            "1" => true,
            "0" => false,
            _ => _file.UseRustLink,
        };
#else
        get => false;
#endif
        set
        {
            _file.UseRustLink = value;
            JsonFile.Save(_path, _file);
        }
    }

    public bool CopyReceivedText
    {
        get => _file.CopyReceivedText;
        set
        {
            _file.CopyReceivedText = value;
            JsonFile.Save(_path, _file);
        }
    }
}

public static class ShellIntegration
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValue = "Lazy Send";
    private const string StartupTaskId = "LazySendStartup";

    public static string SendToPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.SendTo), "Lazy Send.lnk");

    /// <summary>
    /// Registers the lazysend: address for the current user so a pairing link opens the app. A packaged app does
    /// nothing: its manifest registers the address, and a key written from inside the package is only the package's copy.
    /// </summary>
    public static void RegisterAddress()
    {
        if (Packaging.IsPackaged) return;
        string command = $"\"{Environment.ProcessPath}\" \"%1\"";
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(@"Software\Classes\" + LazySendUrl.Scheme);
            using var open = key.CreateSubKey(@"shell\open\command");
            if (open.GetValue(null) as string == command) return;
            key.SetValue(null, "URL:Lazy Send");
            key.SetValue("URL Protocol", "");
            open.SetValue(null, command);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            System.Diagnostics.Trace.TraceWarning($"Could not register the {LazySendUrl.Scheme}: address: {e.Message}");
        }
    }

    public static bool StartWithWindows
    {
        get
        {
            if (Packaging.IsPackaged) return StartupState() is StartupTaskState.Enabled or StartupTaskState.EnabledByPolicy;
            using var key = Registry.CurrentUser.OpenSubKey(RunKey);
            return key?.GetValue(RunValue) is string;
        }
        set
        {
            if (Packaging.IsPackaged)
            {
                SetStartupTask(value);
                return;
            }
            using var key = Registry.CurrentUser.CreateSubKey(RunKey);
            if (value) key.SetValue(RunValue, $"\"{Environment.ProcessPath}\" {App.MinimizedFlag}");
            else key.DeleteValue(RunValue, throwOnMissingValue: false);
        }
    }

    /// <summary>Why the app cannot change the start-with-Windows setting itself, or null when it can.</summary>
    public static string? StartWithWindowsLocked => !Packaging.IsPackaged ? null : StartupState() switch
    {
        StartupTaskState.DisabledByUser => "Start with Windows is turned off in Windows. Turn it on under Settings, Apps, Startup.",
        StartupTaskState.DisabledByPolicy or StartupTaskState.EnabledByPolicy => "Your organization controls whether Lazy Send starts with Windows.",
        _ => null,
    };

    private static StartupTaskState StartupState() => StartupTask.GetAsync(StartupTaskId).AsTask().GetAwaiter().GetResult().State;

    private static void SetStartupTask(bool enable)
    {
        var task = StartupTask.GetAsync(StartupTaskId).AsTask().GetAwaiter().GetResult();
        if (!enable)
        {
            task.Disable();
            return;
        }
        var state = task.RequestEnableAsync().AsTask().GetAwaiter().GetResult();
        if (state is not (StartupTaskState.Enabled or StartupTaskState.EnabledByPolicy))
            throw new InvalidOperationException("Start with Windows is turned off in Windows. Turn it on under Settings, Apps, Startup.");
    }

    // TODO: a packaged app cannot add a Send to entry (its AppData writes stay in the package); a share target would.
    public static bool SendToAvailable => !Packaging.IsPackaged;

    public static bool SendToShortcut
    {
        get => SendToAvailable && File.Exists(SendToPath);
        set
        {
            if (!SendToAvailable) return;
            if (!value)
            {
                File.Delete(SendToPath);
                return;
            }
            var type = Type.GetTypeFromProgID("WScript.Shell") ?? throw new InvalidOperationException("Windows has no shortcut service.");
            dynamic shell = Activator.CreateInstance(type)!;
            try
            {
                dynamic link = shell.CreateShortcut(SendToPath);
                link.TargetPath = Environment.ProcessPath;
                link.Description = "Send to a phone with Lazy Send";
                link.Save();
            }
            finally
            {
                System.Runtime.InteropServices.Marshal.ReleaseComObject(shell);
            }
        }
    }
}
