using Microsoft.Win32.SafeHandles;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

namespace IssuePilot.SignerInstaller;

internal static class OperatorPreflightPolicy
{
    internal static void RequireAdmin(string expectedSid,string actualSid,bool administrator,bool elevated,bool restricted,bool impersonated)
    {
        if(expectedSid!=actualSid || !administrator || !elevated || restricted || impersonated ||
            actualSid is "S-1-5-18" or "S-1-5-19" or "S-1-5-20" ||
            actualSid.StartsWith("S-1-5-80-",StringComparison.Ordinal) ||
            !actualSid.StartsWith("S-1-5-21-",StringComparison.Ordinal))
            throw new InvalidDataException("Exact trusted elevated ordinary administrator identity required.");
    }
    internal static void RequireVolume(uint driveType,string fileSystem,uint flags)
    {
        const uint persistentAcls=0x8,hardlinks=0x00400000;
        if(driveType!=3 || !fileSystem.Equals("NTFS",StringComparison.OrdinalIgnoreCase) ||
            (flags&(persistentAcls|hardlinks))!=(persistentAcls|hardlinks))
            throw new InvalidDataException("Fixed NTFS volume with persistent ACL and hardlink support required.");
    }
    internal static void RequirePublisher(int trustStatus,string? signer)
    {
        if(trustStatus!=0 || signer!="Microsoft Corporation")
            throw new InvalidDataException("Microsoft Authenticode verified signer required.");
    }
}

// Read-only operator preflight source, no executable entry point and no
// reusable authorization capability. No SCM call, no installer mutation.
// Actual elevated operator and official package are not fixture-qualified.
internal static class OperatorPreflight
{
    private static readonly Guid ProgramFilesId=new("905e63b6-c1bf-494e-b29c-65b732d3d21a");
    private static readonly Guid ProgramDataId=new("62ab5d82-fdc1-4dc3-a9dd-070d1d495d97");
    private const string PwshHash="1d95a10b09d3d2de2afbd95b2094a7de1c4c7196381b73c4a47cb3338109861d";
    internal sealed record Report(string SourceCommit,string ManifestSha256,string RuntimeZipSha256,
        string PwshSha256,int PayloadFiles,int RuntimeFiles,bool ExactOperator,bool FixedParents,
        bool PublisherVerified,bool NoInstallerMutation);

    internal sealed class Failure:Exception
    {
        internal string Stage{get;}
        internal Failure(string stage,Exception inner):base("Read-only operator preflight failed.",inner){Stage=stage;}
    }
    internal static Report Run(string expectedAdministratorSid,string packagePath,string manifestDigest,
        string archiveDirectory,string archiveLeaf,string extractedRuntimeDirectory)
    {
        string stage="operator-token";
        try
        {
        VerifyIdentity(expectedAdministratorSid);
        stage="fixed-system-parents";
        // Resolve system-known folders via fixed IDs, not user environment
        // input. Compare to the canonical installation path used by staging.
        string programFiles=KnownFolder(ProgramFilesId,Environment.SpecialFolder.ProgramFiles);
        string programData=KnownFolder(ProgramDataId,Environment.SpecialFolder.CommonApplicationData);
        using var installParent=new PinnedDirectory(programFiles);
        using var fixtureParent=new PinnedDirectory(programData);
        CheckParents(installParent,fixtureParent);
        stage="pinned-manifest-payload";
        using var package=new PinnedDirectory(packagePath);
        using var manifestFile=package.OpenInput("manifest.json");
        InputPolicy.RequireHash(manifestFile,manifestDigest,262144);
        var bytes=new byte[checked((int)manifestFile.Length)];manifestFile.ReadExactly(bytes);
        var manifest=DeploymentManifest.Parse(bytes,manifestDigest);
        using var payload=QualifiedPayload.Open(package,manifest.Payload);
        stage="official-runtime-archive";
        using var archiveParent=new PinnedDirectory(archiveDirectory);
        using var archive=VerifiedRuntimeArchive.OpenOfficial(archiveParent,archiveLeaf,manifest);
        // Match the independently extracted executable to the verified ZIP
        // entry, then check the publisher of the exact held file. No code run.
        using(var entry=new MemoryStream(archive.ReadVerifiedEntry("pwsh.exe"),false))
            InputPolicy.RequireHash(entry,PwshHash,128L*1024*1024);
        stage="runtime-authenticode";
        using var extractedRuntime=new PinnedDirectory(extractedRuntimeDirectory);
        using var exe=extractedRuntime.OpenInput("pwsh.exe");
        InputPolicy.RequireHash(exe,PwshHash,128L*1024*1024);
        string exePath=Path.Combine(extractedRuntime.PathName,"pwsh.exe");
        AuthenticodeProof.VerifyMicrosoft(exe.SafeFileHandle,exePath);
        InputPolicy.RequireHash(exe,PwshHash,128L*1024*1024);
        Native.AssertPath(exe.SafeFileHandle,exePath,false);
        stage="final-held-recheck";
        payload.Revalidate();
        CheckParents(installParent,fixtureParent);
        VerifyIdentity(expectedAdministratorSid);
        return new(InputPolicy.SourceCommit,manifestDigest.ToUpperInvariant(),InputPolicy.RuntimeZipSha256,
            PwshHash,manifest.Payload.Count,archive.Inventory.Count,true,true,true,true);
        }
        catch(Exception ex) when(ex is not OutOfMemoryException){throw new Failure(stage,ex);}
    }

    private static void CheckParents(PinnedDirectory installParent,PinnedDirectory fixtureParent)
    {
        installParent.AssertFixedSystemParent();
        fixtureParent.AssertFixedSystemParent();
        installParent.RequireVolumeFeatures();
        fixtureParent.RequireVolumeFeatures();
        installParent.RequireAbsentChild("IssuePilotSigner");
        fixtureParent.RequireAbsentChild("IssuePilotSignerFixture");
    }
    private static void VerifyIdentity(string expected)
    {
        var expectedSid=new SecurityIdentifier(expected);
        using var impersonated=WindowsIdentity.GetCurrent(true);
        using var current=WindowsIdentity.GetCurrent();
        if(!GetTokenInformation(current.AccessToken,20,out int elevation,4,out uint returned) || returned!=4)
            throw new Win32Exception(Marshal.GetLastWin32Error(),"Read exact token elevation");
        OperatorPreflightPolicy.RequireAdmin(expectedSid.Value,current.User?.Value??"",
            new WindowsPrincipal(current).IsInRole(WindowsBuiltInRole.Administrator),elevation==1,
            IsTokenRestricted(current.AccessToken),impersonated is not null);
    }
    private static string KnownFolder(Guid id,Environment.SpecialFolder folder)
    {
        int result=SHGetKnownFolderPath(ref id,0,IntPtr.Zero,out IntPtr path);
        if(result!=0)Marshal.ThrowExceptionForHR(result);
        try
        {
            string value=InputPolicy.LocalPath(Marshal.PtrToStringUni(path)??"");
            if(!value.Equals(Environment.GetFolderPath(folder),StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Known folder path mismatch.");
            return value;
        }
        finally{Marshal.FreeCoTaskMem(path);}
    }
    [DllImport("advapi32.dll",SetLastError=true)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetTokenInformation(SafeAccessTokenHandle token,int kind,out int value,uint size,out uint returned);
    [DllImport("advapi32.dll")]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsTokenRestricted(SafeAccessTokenHandle token);
    [DllImport("shell32.dll")]
    private static extern int SHGetKnownFolderPath(ref Guid folder,uint flags,IntPtr token,out IntPtr path);
}
