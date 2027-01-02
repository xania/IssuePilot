using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;

internal static class Program
{
    internal const string Name = "IssuePilotSigner";
    private static readonly ServiceMain MainCallback = RunService;

    public static int Main(string[] args)
    {
        // No console/argument-driven signing entrypoint.
        if (!OperatingSystem.IsWindows() || args.Length != 0) return 2;
        var table = new[] { new ServiceEntry { Name = Name, Main = MainCallback }, new ServiceEntry() };
        return StartServiceCtrlDispatcher(table) ? 0 : Marshal.GetLastWin32Error();
    }

    private static void RunService(int argc, IntPtr argv)
    {
        using var service = new SignerService();
        service.Run(argc == 1);
    }

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate void ServiceMain(int argc, IntPtr argv);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ServiceEntry { public string? Name; public ServiceMain? Main; }
    [DllImport("advapi32.dll", EntryPoint = "StartServiceCtrlDispatcherW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool StartServiceCtrlDispatcher([In] ServiceEntry[] serviceTable);
}

internal sealed class SignerService : IDisposable
{
    private const uint OwnProcess = 0x10, StopAccepted = 1, ShutdownAccepted = 4;
    private const uint Stopped = 1, StartPending = 2, Running = 4, StopPending = 3;
    private readonly CancellationTokenSource stop = new();
    private readonly Handler callback;
    private IntPtr statusHandle;

    internal SignerService() => callback = Control;
    // Native callback owns only cancellation signalling. Lifecycle/status and
    // the single child belong exclusively to the ServiceMain execution.
    private uint Control(uint code, uint eventType, IntPtr eventData, IntPtr context)
    {
        if (code == 1 || code == 5) stop.Cancel();
        return 0;
    }

    private void Report(uint state, uint error = 0, uint wait = 0)
    {
        var status = new ServiceStatus
        {
            ServiceType = OwnProcess, CurrentState = state,
            ControlsAccepted = state == Running ? StopAccepted | ShutdownAccepted : 0,
            Win32ExitCode = error, WaitHint = wait,
            CheckPoint = wait == 0 ? 0u : 1u
        };
        if (!SetServiceStatus(statusHandle, ref status))
            throw new InvalidOperationException("SCM status update failed.");
    }

    internal static string PlainFile(string path)
    {
        var file = new FileInfo(path);
        if (!file.Exists || file.Attributes.HasFlag(FileAttributes.ReparsePoint))
            throw new InvalidOperationException("Trusted installed service file unavailable.");
        for (var dir = file.Directory; dir is not null; dir = dir.Parent)
            if (!dir.Exists || dir.Attributes.HasFlag(FileAttributes.ReparsePoint))
                throw new InvalidOperationException("Trusted installation path is linked or missing.");
        return file.FullName;
    }

    private static string RequireServiceInstallation(out SecurityIdentifier serviceSid)
    {
        using var identity = WindowsIdentity.GetCurrent();
        serviceSid = (SecurityIdentifier)new NTAccount(@"NT SERVICE\IssuePilotSigner").Translate(typeof(SecurityIdentifier));
        var administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        if (!string.Equals(identity.Name, @"NT SERVICE\IssuePilotSigner", StringComparison.OrdinalIgnoreCase)
            || identity.User is null || !serviceSid.Equals(identity.User) || identity.Groups is null || identity.Groups.Contains(administrators)
            || new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator) || !IsTokenRestricted(identity.AccessToken))
            throw new InvalidOperationException("Restricted signing service identity required.");
        // For an already-restricted effective token, CheckTokenMembership
        // requires the exact enabled SID to appear in the restricting SID list.
        var binarySid = new byte[serviceSid.BinaryLength];
        serviceSid.GetBinaryForm(binarySid, 0);
        if (!CheckTokenMembership(IntPtr.Zero, binarySid, out var member) || !member)
            throw new InvalidOperationException("Exact restricting service SID required.");
        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var expected = Path.Combine(programFiles, "IssuePilotSigner");
        if (!string.Equals(Path.TrimEndingDirectorySeparator(AppContext.BaseDirectory), expected,
            StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Trusted service installation required.");
        return PlainDirectory(expected);
    }

    private static ProcessStartInfo FixedRunner(string expected)
    {
        // The service gets its own full reviewed distribution; never grant
        // it access to the dispatcher's existing owner-only runtime.
        var windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
        var scratch = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            "IssuePilotSignerFixture", "private", "temp");
        return CreateRunnerInfo(expected, windows, system, scratch);
    }

    internal static string PlainDirectory(string path)
    {
        var directory = new DirectoryInfo(path);
        for (var part = directory; part is not null; part = part.Parent)
            if (!part.Exists || part.Attributes.HasFlag(FileAttributes.ReparsePoint))
                throw new InvalidOperationException("Trusted runner directory unavailable.");
        return directory.FullName;
    }

    // Private pure launch-plan builder; no process or signing action here.
    // FixedRunner above is the sole production caller after identity checks.
    private static ProcessStartInfo CreateRunnerInfo(string installed, string windows, string system, string scratch)
    {
        var expected = PlainDirectory(installed);
        var runtime = PlainDirectory(Path.Combine(expected, "runtime"));
        var modules = PlainDirectory(Path.Combine(runtime, "Modules"));
        var executable = PlainFile(Path.Combine(runtime, "pwsh.exe"));
        var runner = PlainFile(Path.Combine(expected, "service-runner.ps1"));
        var info = new ProcessStartInfo(executable) { WorkingDirectory = expected, UseShellExecute = false,
            CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var arg in new[] { "-NoLogo", "-NoProfile", "-NonInteractive", "-File", runner })
            info.ArgumentList.Add(arg);
        // Do not inherit credentials, startup hooks, module paths, PATH or
        // user configuration from the launching environment.
        info.Environment.Clear();
        info.Environment["SystemRoot"] = PlainDirectory(windows);
        info.Environment["windir"] = info.Environment["SystemRoot"];
        info.Environment["PATH"] = PlainDirectory(system) + Path.PathSeparator + info.Environment["SystemRoot"];
        info.Environment["PSModulePath"] = modules;
        info.Environment["TEMP"] = PlainDirectory(scratch);
        info.Environment["TMP"] = info.Environment["TEMP"];
        info.Environment["POWERSHELL_TELEMETRY_OPTOUT"] = "1";
        info.Environment["POWERSHELL_UPDATECHECK"] = "Off";
        return info;
    }

    internal void Run(bool validServiceArguments)
    {
        statusHandle = RegisterServiceCtrlHandlerEx(Program.Name, callback, IntPtr.Zero);
        if (statusHandle == IntPtr.Zero) return;
        Process? runner = null;
        uint failure = 0;
        try
        {
            Report(StartPending, wait: 10000);
            if (!validServiceArguments) throw new InvalidOperationException("Service arguments forbidden.");
            var installed = RequireServiceInstallation(out var serviceSid);
            if (FixtureBootstrap.IsBootstrapConfiguration(installed))
            {
                Report(Running);
                FixtureBootstrap.Run(serviceSid, stop.Token);
                return;
            }
            FixtureBootstrap.RequireCompletedFixture(serviceSid);
            runner = Process.Start(FixedRunner(installed)) ?? throw new InvalidOperationException("Fixed runner launch failed.");
            runner.StandardInput.Close();
            // No raw process output persists. The fixed runner emits no secrets.
            runner.OutputDataReceived += (_, _) => { };
            runner.ErrorDataReceived += (_, _) => { };
            runner.BeginOutputReadLine();
            runner.BeginErrorReadLine();
            Report(Running);
            while (!stop.IsCancellationRequested && !runner.WaitForExit(250)) { }
            if (!stop.IsCancellationRequested) failure = 1067; // unexpected process exit
        }
        catch { failure = 1067; }
        finally
        {
            try
            {
                if (runner is not null && !runner.HasExited)
                {
                    Report(StopPending, wait: 5000);
                    runner.Kill(entireProcessTree: true);
                    if (!runner.WaitForExit(5000)) failure = 1067;
                }
            }
            catch { failure = 1067; }
            finally
            {
                runner?.Dispose();
                try { Report(Stopped, failure); } catch { /* no raw failure details */ }
            }
        }
    }

    public void Dispose() => stop.Dispose();

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate uint Handler(uint control, uint eventType, IntPtr eventData, IntPtr context);
    [StructLayout(LayoutKind.Sequential)]
    private struct ServiceStatus
    {
        public uint ServiceType, CurrentState, ControlsAccepted, Win32ExitCode,
            ServiceSpecificExitCode, CheckPoint, WaitHint;
    }
    [DllImport("advapi32.dll", EntryPoint = "RegisterServiceCtrlHandlerExW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr RegisterServiceCtrlHandlerEx(string name, Handler handler, IntPtr context);
    [DllImport("advapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsTokenRestricted(Microsoft.Win32.SafeHandles.SafeAccessTokenHandle token);
    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CheckTokenMembership(IntPtr token, byte[] sid, [MarshalAs(UnmanagedType.Bool)] out bool isMember);
    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetServiceStatus(IntPtr handle, ref ServiceStatus status);
}