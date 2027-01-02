$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if(!$IsWindows){throw 'Windows signer host fixture requires Windows.'}
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-signer-runtime-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
try{
    $src=Join-Path $root 'src';$empty=Join-Path $root 'empty-source'
    $null=New-Item -ItemType Directory -Path $src,$empty
    Copy-Item -LiteralPath "$PSScriptRoot/../signer-host/Program.cs","$PSScriptRoot/../signer-host/FixtureBootstrap.cs","$PSScriptRoot/../signer-host/IssuePilotSigner.csproj" -Destination $src
    $project=Join-Path $src 'IssuePilotSigner.csproj'
    & dotnet build $project -c Release --source $empty -v:q
    if($LASTEXITCODE){throw 'Offline signer host build failed.'}
    $assembly=Join-Path $src 'bin/Release/net10.0-windows/IssuePilotSigner.dll'
    & dotnet $assembly 'bootstrap' | Out-Null
    if($LASTEXITCODE -ne 2){throw 'Argument-driven bootstrap entrypoint was accepted.'}
    & dotnet $assembly | Out-Null
    if($LASTEXITCODE -ne 1063){throw 'Non-SCM host invocation did not fail closed.'}
    $harness=Join-Path $root 'harness';$null=New-Item -ItemType Directory -Path $harness
    Set-Content -LiteralPath (Join-Path $harness 'Fixture.csproj') -Value '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0-windows</TargetFramework><ImplicitUsings>enable</ImplicitUsings></PropertyGroup></Project>'
    @"
using System.Diagnostics;
using System.Reflection;
var root = args[0];
var asm = Assembly.LoadFrom(args[1]);
var method = asm.GetType("SignerService")!.GetMethod("CreateRunnerInfo", BindingFlags.NonPublic | BindingFlags.Static)!;
string install = Path.Combine(root, "installed"), modules = Path.Combine(install, "runtime", "Modules");
string scratch = Path.Combine(root, "scratch"), windows = Path.Combine(root, "windows"), system = Path.Combine(windows, "System32");
foreach (var path in new[] { modules, scratch, system }) Directory.CreateDirectory(path);
string exe = Path.Combine(install, "runtime", "pwsh.exe"), runner = Path.Combine(install, "service-runner.ps1");
File.WriteAllText(exe, "not an executable"); File.WriteAllText(runner, "not an executable script");
foreach (var variable in new[] { "SSH_AUTH_SOCK", "GH_TOKEN", "DOTNET_STARTUP_HOOKS", "PSModulePath" })
    Environment.SetEnvironmentVariable(variable, "untrusted-fixture-value");
ProcessStartInfo Plan() => (ProcessStartInfo)method.Invoke(null, new object[] { install, windows, system, scratch })!;
void Require(bool condition, string message) { if (!condition) throw new Exception(message); }
void Rejected(Action action) {
    try { action(); } catch (TargetInvocationException ex) when (ex.InnerException is InvalidOperationException) { return; }
    throw new Exception("Expected launch-plan rejection.");
}
var plan = Plan();
Require(plan.FileName == exe && plan.WorkingDirectory == install && !plan.UseShellExecute, "Wrong executable or CWD");
Require(plan.ArgumentList.SequenceEqual(new[] { "-NoLogo", "-NoProfile", "-NonInteractive", "-File", runner }), "Wrong arguments");
Require(plan.RedirectStandardInput && plan.RedirectStandardOutput && plan.RedirectStandardError, "Unexpected inherited process handle");
var expected = new Dictionary<string,string> {
    ["SystemRoot"] = windows, ["windir"] = windows, ["PATH"] = system + Path.PathSeparator + windows,
    ["PSModulePath"] = modules, ["TEMP"] = scratch, ["TMP"] = scratch,
    ["POWERSHELL_TELEMETRY_OPTOUT"] = "1", ["POWERSHELL_UPDATECHECK"] = "Off"
};
Require(plan.Environment.Count == expected.Count && expected.All(pair => plan.Environment.TryGetValue(pair.Key, out var value) && value == pair.Value), "Unexpected child environment");
File.Delete(exe); Rejected(() => Plan()); File.WriteAllText(exe, "not an executable");
Directory.Delete(modules); Rejected(() => Plan()); Directory.CreateDirectory(modules);
Directory.Delete(scratch); Rejected(() => Plan());
Console.WriteLine("PASS: actual compiled launch-plan fixed runtime, arguments, CWD and clean environment; missing components fail closed, no service or child started.");
var bootstrap = asm.GetType("FixtureBootstrap")!;
MethodInfo Method(string name) => bootstrap.GetMethod(name, BindingFlags.NonPublic | BindingFlags.Static)!;
bool Mode(string json) => (bool)Method("ParseMode").Invoke(null, new object[] { System.Text.Encoding.UTF8.GetBytes(json) })!;
Require(Mode("{\"mode\":\"disposable-fixture-bootstrap\"}"), "Explicit bootstrap mode not accepted");
Require(!Mode("{\"mode\":\"disposable-fixture\",\"identity\":\"fixture\",\"publicKey\":\"fixture\",\"repositories\":[]}"), "Signing config confused with bootstrap");
foreach (var invalid in new[] { "{\"mode\":\"production\"}", "{\"mode\":\"disposable-fixture-bootstrap\",\"path\":\"elsewhere\"}", "{\"mode\":\"disposable-fixture-bootstrap\",\"mode\":\"disposable-fixture-bootstrap\"}", "{\"mode\":[\"disposable-fixture-bootstrap\"]}" })
    Rejected(() => Mode(invalid));
Directory.CreateDirectory(scratch);
var openssh = Path.Combine(system, "OpenSSH"); Directory.CreateDirectory(openssh);
var ssh = Path.Combine(openssh, "ssh-keygen.exe"); File.WriteAllText(ssh, "not executable");
var privateRoot = Path.Combine(root, "private"); Directory.CreateDirectory(privateRoot);
var keygen = (ProcessStartInfo)Method("BuildKeygenInfo").Invoke(null, new object[] { system, windows, privateRoot, scratch })!;
Require(keygen.FileName == ssh && keygen.WorkingDirectory == privateRoot && !keygen.UseShellExecute, "Unexpected fixture generator path/CWD");
Require(keygen.ArgumentList.SequenceEqual(new[] { "-q", "-t", "ed25519", "-N", "", "-C", "issuepilot-disposable-fixture", "-f", Path.Combine(privateRoot, "disposable-key") }), "Unexpected generator arguments");
Require(keygen.Environment.Count == 5 && keygen.RedirectStandardInput && !keygen.Environment.ContainsKey("SSH_AUTH_SOCK") && !keygen.Environment.ContainsKey("DOTNET_STARTUP_HOOKS"), "Unexpected generator environment");
string claim = Path.Combine(privateRoot, "bootstrap.claim");
Method("RequireAbsent").Invoke(null, new object[] { claim });
Method("CreateOnly").Invoke(null, new object[] { claim, new byte[] { 1, 2, 3 } });
Rejected(() => Method("RequireAbsent").Invoke(null, new object[] { claim }));
try { Method("CreateOnly").Invoke(null, new object[] { claim, new byte[] { 9 } }); throw new Exception("Bootstrap claim overwritten"); }
catch (TargetInvocationException ex) when (ex.InnerException is IOException) { }
Require(File.ReadAllBytes(claim).SequenceEqual(new byte[] { 1, 2, 3 }), "Claim changed on repeat");
byte[] header = Convert.FromHexString("0000000B7373682D6564323535313900000020"), blob = new byte[51]; header.CopyTo(blob, 0);
string validPublic = "ssh-ed25519 " + Convert.ToBase64String(blob);
string Public(string input) => (string)Method("ParsePublicKey").Invoke(null, new object[] { System.Text.Encoding.ASCII.GetBytes(input) })!;
Require(Public(validPublic + " issuepilot-disposable-fixture\n") == validPublic, "Valid disposable public key not parsed");
Rejected(() => Public(validPublic + " foreign\n"));
Rejected(() => Public(validPublic + " issuepilot-disposable-fixture\nextra"));
Console.WriteLine("PASS: exact immutable bootstrap mode, fixed system keygen plan, create-only claim and validated public key; no keygen/service started.");
var sid = new System.Security.Principal.SecurityIdentifier("S-1-5-80-1-2-3-4-5");
var systemSid = new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.LocalSystemSid, null);
var broadSid = new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.BuiltinUsersSid, null);
var acl = new System.Security.AccessControl.DirectorySecurity();
acl.SetOwner(systemSid); acl.SetAccessRuleProtection(true, false);
acl.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(sid, System.Security.AccessControl.FileSystemRights.FullControl,
    System.Security.AccessControl.InheritanceFlags.ContainerInherit | System.Security.AccessControl.InheritanceFlags.ObjectInherit,
    System.Security.AccessControl.PropagationFlags.None, System.Security.AccessControl.AccessControlType.Allow));
Method("RequireServiceOnlyAcl").Invoke(null, new object[] { acl, sid, true });
acl.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(broadSid, System.Security.AccessControl.FileSystemRights.Read, System.Security.AccessControl.AccessControlType.Allow));
Rejected(() => Method("RequireServiceOnlyAcl").Invoke(null, new object[] { acl, sid, true }));
var raw = new System.Security.AccessControl.RawAcl(2, 1);
raw.InsertAce(0, new System.Security.AccessControl.CommonAce(
    System.Security.AccessControl.AceFlags.ContainerInherit | System.Security.AccessControl.AceFlags.ObjectInherit,
    System.Security.AccessControl.AceQualifier.AccessAllowed, (int)System.Security.AccessControl.FileSystemRights.FullControl, sid, true, new byte[4]));
var descriptor = new System.Security.AccessControl.RawSecurityDescriptor(
    System.Security.AccessControl.ControlFlags.DiscretionaryAclPresent | System.Security.AccessControl.ControlFlags.DiscretionaryAclProtected,
    systemSid, null, null, raw);
var encoded = new byte[descriptor.BinaryLength]; descriptor.GetBinaryForm(encoded, 0);
var unusual = new System.Security.AccessControl.DirectorySecurity(); unusual.SetSecurityDescriptorBinaryForm(encoded);
Rejected(() => Method("RequireServiceOnlyAcl").Invoke(null, new object[] { unusual, sid, true }));
Console.WriteLine("PASS: protected service-only in-memory ACL accepted and broad read / callback ACE rejected, no ACL writes.");
"@ | Set-Content -LiteralPath (Join-Path $harness 'Program.cs')
    $fixture=Join-Path $harness 'Fixture.csproj'
    & dotnet build $fixture -c Release --source $empty -v:q
    if($LASTEXITCODE){throw 'Offline launch-plan fixture build failed.'}
    & dotnet (Join-Path $harness 'bin/Release/net10.0-windows/Fixture.dll') $root $assembly
    if($LASTEXITCODE){throw 'Launch-plan fixture failed.'}
    # An ordinary caller cannot enter the actual runner, regardless of plan.
    $child=& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File "$PSScriptRoot/../service-runner.ps1" 2>&1
    if($LASTEXITCODE -eq 0 -or ($child -join " ") -notmatch 'Service identity required'){throw 'Ordinary caller entered service runner.'}
    'PASS: actual runner rejects ordinary identity before loading helpers.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if(!$resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-signer-runtime-[a-f0-9]{32}$'){throw 'Unsafe fixture cleanup path.'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}