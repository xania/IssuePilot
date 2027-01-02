using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;

internal static class FixtureBootstrap
{
    private const string BootstrapMode = "disposable-fixture-bootstrap";
    private const string SigningMode = "disposable-fixture";
    private const string KeyName = "disposable-key";
    private const string Comment = "issuepilot-disposable-fixture";

    internal static bool IsBootstrapConfiguration(string installed)
    {
        var path = SignerService.PlainFile(Path.Combine(installed, "fixture-service.json"));
        return ParseMode(ReadBounded(path, 4096));
    }

    private static bool ParseMode(byte[] bytes)
    {
        using var doc = JsonDocument.Parse(bytes);
        if (doc.RootElement.ValueKind != JsonValueKind.Object)
            throw new InvalidOperationException("Invalid fixture configuration.");
        var names = new HashSet<string>(StringComparer.Ordinal);
        foreach (var property in doc.RootElement.EnumerateObject())
            if (!names.Add(property.Name)) throw new InvalidOperationException("Duplicate fixture configuration field.");
        if (!doc.RootElement.TryGetProperty("mode", out var mode) || mode.ValueKind != JsonValueKind.String)
            throw new InvalidOperationException("Invalid fixture mode.");
        if (mode.GetString() == BootstrapMode && names.SetEquals(new[] { "mode" })) return true;
        if (mode.GetString() == SigningMode && names.SetEquals(new[] { "mode", "identity", "publicKey", "repositories" })) return false;
        throw new InvalidOperationException("Unsupported fixture configuration.");
    }

    private static byte[] ReadBounded(string path, int maximum)
    {
        using var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.None);
        if (input.Length <= 0 || input.Length > maximum) throw new InvalidOperationException("Invalid fixture file length.");
        var bytes = new byte[(int)input.Length];
        input.ReadExactly(bytes);
        if (input.ReadByte() != -1) throw new InvalidOperationException("Fixture file length changed.");
        return bytes;
    }

    private static void RequireAbsent(string path)
    {
        try { _ = File.GetAttributes(path); }
        catch (FileNotFoundException) { return; }
        catch (DirectoryNotFoundException) { return; }
        throw new InvalidOperationException("Existing fixture bootstrap artifact; not retrying.");
    }

    private static void CreateOnly(string path, byte[] bytes)
    {
        using var file = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        file.Write(bytes);
        file.Flush(true);
    }

    private static void RequireServiceOnlyAcl(FileSystemSecurity acl, SecurityIdentifier serviceSid, bool directory)
    {
        var system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
        var administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        var raw = new RawSecurityDescriptor(acl.GetSecurityDescriptorBinaryForm(), 0);
        var owner = raw.Owner;
        if (owner is null || (!serviceSid.Equals(owner) && (!directory || (!system.Equals(owner) && !administrators.Equals(owner)))))
            throw new InvalidOperationException("Fixture private owner invalid.");
        if (directory && !acl.AreAccessRulesProtected)
            throw new InvalidOperationException("Fixture private ACL must be protected.");
        // Inspect the raw DACL, not only managed access-rule projections,
        // which could omit unusual callback/object or unsupported ACEs.
        var dacl = raw.DiscretionaryAcl;
        if ((raw.ControlFlags & ControlFlags.DiscretionaryAclPresent) == 0 || dacl is null || dacl.Count != 1 ||
            dacl[0] is not CommonAce ace || ace.IsCallback || ace.AceQualifier != AceQualifier.AccessAllowed ||
            !serviceSid.Equals(ace.SecurityIdentifier) ||
            (directory ? (ace.AceFlags != (AceFlags.ContainerInherit | AceFlags.ObjectInherit) ||
                (ace.AccessMask & (int)FileSystemRights.FullControl) != (int)FileSystemRights.FullControl) :
                (ace.AceFlags != AceFlags.None && ace.AceFlags != AceFlags.Inherited) ||
                (ace.AccessMask & (int)FileSystemRights.ReadData) == 0))
            throw new InvalidOperationException("Fixture private ACL must grant only the exact service SID.");
    }

    private static ProcessStartInfo BuildKeygenInfo(string system, string windows, string privateRoot, string scratch)
    {
        var executable = SignerService.PlainFile(Path.Combine(system, "OpenSSH", "ssh-keygen.exe"));
        var key = Path.Combine(SignerService.PlainDirectory(privateRoot), KeyName);
        var info = new ProcessStartInfo(executable) { WorkingDirectory = privateRoot, UseShellExecute = false,
            CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var arg in new[] { "-q", "-t", "ed25519", "-N", "", "-C", Comment, "-f", key })
            info.ArgumentList.Add(arg);
        info.Environment.Clear();
        info.Environment["SystemRoot"] = SignerService.PlainDirectory(windows);
        info.Environment["windir"] = info.Environment["SystemRoot"];
        info.Environment["PATH"] = SignerService.PlainDirectory(system) + Path.PathSeparator + info.Environment["SystemRoot"];
        info.Environment["TEMP"] = SignerService.PlainDirectory(scratch);
        info.Environment["TMP"] = info.Environment["TEMP"];
        return info;
    }

    private static string ParsePublicKey(byte[] bytes)
    {
        if (bytes.Length == 0 || bytes.Length > 256 || bytes.Any(b => b > 127))
            throw new InvalidOperationException("Invalid fixture public key.");
        var line = Encoding.ASCII.GetString(bytes).TrimEnd('\r', '\n');
        var parts = line.Split(' ');
        if (parts.Length != 3 || parts[0] != "ssh-ed25519" || parts[2] != Comment || parts[1].Length != 68)
            throw new InvalidOperationException("Invalid disposable Ed25519 public key.");
        var blob = Convert.FromBase64String(parts[1]);
        var header = Convert.FromHexString("0000000B7373682D6564323535313900000020");
        if (blob.Length != 51 || !blob.AsSpan(0, header.Length).SequenceEqual(header) || Convert.ToBase64String(blob) != parts[1])
            throw new InvalidOperationException("Invalid disposable Ed25519 public key blob.");
        return parts[0] + " " + parts[1];
    }

    internal static void RequireCompletedFixture(SecurityIdentifier serviceSid)
    {
        var root = SignerService.PlainDirectory(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "IssuePilotSignerFixture"));
        var privateRoot = SignerService.PlainDirectory(Path.Combine(root, "private"));
        var scratch = SignerService.PlainDirectory(Path.Combine(privateRoot, "temp"));
        var publicRoot = SignerService.PlainDirectory(Path.Combine(root, "public"));
        RequireServiceOnlyAcl(new DirectoryInfo(privateRoot).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner), serviceSid, true);
        RequireServiceOnlyAcl(new DirectoryInfo(scratch).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner), serviceSid, true);
        var key = Path.Combine(privateRoot, KeyName);
        var claim = Path.Combine(privateRoot, "bootstrap.claim");
        var complete = Path.Combine(privateRoot, "bootstrap.complete");
        var canary = Path.Combine(privateRoot, "read-canary");
        foreach (var name in new[] { key, key + ".pub", claim, complete, canary })
            RequireServiceOnlyAcl(new FileInfo(SignerService.PlainFile(name)).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner), serviceSid, false);
        var publicKey = ParsePublicKey(ReadBounded(key + ".pub", 256));
        var expected = Encoding.ASCII.GetBytes(publicKey + "\n");
        if (!ReadBounded(claim, 64).AsSpan().SequenceEqual(Encoding.ASCII.GetBytes("disposable-fixture-bootstrap-v1")) ||
            !ReadBounded(complete, 256).AsSpan().SequenceEqual(expected) ||
            !ReadBounded(SignerService.PlainFile(Path.Combine(publicRoot, KeyName + ".pub")), 256).AsSpan().SequenceEqual(expected) ||
            new FileInfo(canary).Length != 32)
            throw new InvalidOperationException("Incomplete or mismatched fixture bootstrap state.");
    }
    internal static void Run(SecurityIdentifier serviceSid, CancellationToken cancellation)
    {
        // The only caller is the SCM host after its exact restricted-token
        // and installed configuration checks. No request path or command is accepted.
        var root = SignerService.PlainDirectory(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "IssuePilotSignerFixture"));
        var privateRoot = SignerService.PlainDirectory(Path.Combine(root, "private"));
        var scratch = SignerService.PlainDirectory(Path.Combine(privateRoot, "temp"));
        var publicRoot = SignerService.PlainDirectory(Path.Combine(root, "public"));
        // Before any key generation, verify a protected, inheritable,
        // service-only ACL and non-ordinary-owner of the private directory.
        RequireServiceOnlyAcl(new DirectoryInfo(privateRoot).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner), serviceSid, true);
        RequireServiceOnlyAcl(new DirectoryInfo(scratch).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner), serviceSid, true);
        var claim = Path.Combine(privateRoot, "bootstrap.claim");
        var complete = Path.Combine(privateRoot, "bootstrap.complete");
        var key = Path.Combine(privateRoot, KeyName);
        var canary = Path.Combine(privateRoot, "read-canary");
        var publicExport = Path.Combine(publicRoot, KeyName + ".pub");
        foreach (var artifact in new[] { claim, complete, key, key + ".pub", canary, publicExport }) RequireAbsent(artifact);
        var info = BuildKeygenInfo(Environment.GetFolderPath(Environment.SpecialFolder.System),
            Environment.GetFolderPath(Environment.SpecialFolder.Windows), privateRoot, scratch);
        cancellation.ThrowIfCancellationRequested();
        CreateOnly(claim, Encoding.ASCII.GetBytes("disposable-fixture-bootstrap-v1"));
        // Never remove claims or partial artifacts, including on cancellation.
        using (var process = Process.Start(info) ?? throw new InvalidOperationException("Fixture keygen launch failed."))
        {
            try
            {
                process.StandardInput.Close();
                process.OutputDataReceived += (_, _) => { };
                process.ErrorDataReceived += (_, _) => { };
                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                var deadline = Stopwatch.StartNew();
                while (!process.WaitForExit(100))
                {
                    cancellation.ThrowIfCancellationRequested();
                    if (deadline.ElapsedMilliseconds > 10000) throw new InvalidOperationException("Fixture keygen timed out.");
                }
                if (process.ExitCode != 0) throw new InvalidOperationException("Fixture keygen failed.");
            }
            finally
            {
                if (!process.HasExited) { process.Kill(entireProcessTree: true); process.WaitForExit(2000); }
            }
        }
        cancellation.ThrowIfCancellationRequested();
        var privateFile = SignerService.PlainFile(key);
        RequireServiceOnlyAcl(new FileInfo(privateFile).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner), serviceSid, false);
        var publicKey = ParsePublicKey(ReadBounded(SignerService.PlainFile(key + ".pub"), 256));
        CreateOnly(canary, System.Security.Cryptography.RandomNumberGenerator.GetBytes(32));
        RequireServiceOnlyAcl(new FileInfo(canary).GetAccessControl(AccessControlSections.Access | AccessControlSections.Owner), serviceSid, false);
        var result = Encoding.ASCII.GetBytes(publicKey + "\n");
        // The public export contains only the validated public key. The
        // private completion marker is written last and binds subsequent signing.
        CreateOnly(publicExport, result);
        CreateOnly(complete, result);
        RequireCompletedFixture(serviceSid);
    }
}