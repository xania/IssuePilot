using IssuePilot.SignerInstaller;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Security.Cryptography;
using System.ComponentModel;

static class Fixture
{
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true,ExactSpelling=true)]
    [return:MarshalAs(UnmanagedType.Bool)]
    static extern bool CreateHardLinkW(string newName,string existing,IntPtr unused);
    static void Denied(Action action)
    {
        try { action(); }
        catch (InvalidDataException) { return; }
        catch (Win32Exception) { return; }
        catch (IOException) { return; }
        catch (ObjectDisposedException) { return; }
        catch (OperatorPreflight.Failure) { return; }
        throw new Exception("Expected rejection.");
    }
    private sealed class NonSeekable : MemoryStream
    {
        public NonSeekable(byte[] value):base(value) {}
        public override bool CanSeek=>false;
    }
    static void Main()
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        var identity=WindowsIdentity.GetCurrent();
        bool admin=new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        RequireReadOnlyImports();
        const string operatorSid="S-1-5-21-1-2-3-1001";
        OperatorPreflightPolicy.RequireAdmin(operatorSid,operatorSid,true,true,false,false);
        Denied(()=>OperatorPreflightPolicy.RequireAdmin(operatorSid,"S-1-5-21-1-2-3-1002",true,true,false,false));
        Denied(()=>OperatorPreflightPolicy.RequireAdmin(operatorSid,operatorSid,false,true,false,false));
        Denied(()=>OperatorPreflightPolicy.RequireAdmin(operatorSid,operatorSid,true,false,false,false));
        Denied(()=>OperatorPreflightPolicy.RequireAdmin(operatorSid,operatorSid,true,true,true,false));
        Denied(()=>OperatorPreflightPolicy.RequireAdmin(operatorSid,operatorSid,true,true,false,true));
        Denied(()=>OperatorPreflightPolicy.RequireAdmin("S-1-5-18","S-1-5-18",true,true,false,false));
        OperatorPreflightPolicy.RequireVolume(3,"NTFS",0x00400008);
        Denied(()=>OperatorPreflightPolicy.RequireVolume(4,"NTFS",0x00400008));
        Denied(()=>OperatorPreflightPolicy.RequireVolume(3,"FAT32",0x00400008));
        Denied(()=>OperatorPreflightPolicy.RequireVolume(3,"NTFS",8));
        OperatorPreflightPolicy.RequirePublisher(0,"Microsoft Corporation");
        Denied(()=>OperatorPreflightPolicy.RequirePublisher(1,"Microsoft Corporation"));
        Denied(()=>OperatorPreflightPolicy.RequirePublisher(0,"Other Publisher"));
        Denied(()=>OperatorPreflightPolicy.RequirePublisher(0,null));
        // Actual ordinary token must fail before any path, package or trust
        // provider is reached. Deliberately invalid later arguments.
        if(!admin)Denied(()=>OperatorPreflight.Run(identity.User!.Value,"","", "","",""));
        else Console.WriteLine("Administrator CI: actual operator preflight not invoked.");
        Console.WriteLine(admin?"Pure operator preflight policies passed; actual token rejection skipped on admin CI.":"Pure operator preflight policies and actual nonadmin rejection passed; no elevated preflight invoked.");
        foreach(var bad in new[]{"../x","a//b","a/..","a\\b","a:stream","CON.txt","a.","a ","COM¹"})
            Denied(()=>InputPolicy.ArchivePath(bad));
        foreach(var bad in new[]{@"C:\a\..\b",@"\\host\share\file",@"C:\a:stream"})
            Denied(()=>InputPolicy.LocalPath(bad));
        if (InputPolicy.ArchivePath("Modules/a.psd1")!="Modules/a.psd1") throw new Exception("Valid archive path.");
        Denied(()=>InputPolicy.RequireFileIdentity(true,false,1));
        Denied(()=>InputPolicy.RequireFileIdentity(false,true,1));
        Denied(()=>InputPolicy.RequireFileIdentity(false,false,2));
        InputPolicy.RequireFileIdentity(false,false,1);
        var trustedParent=new RawSecurityDescriptor("O:SYD:(A;;FA;;;SY)(A;;0x001200a9;;;BU)(A;;0x00000004;;;BU)(A;OICIIO;FA;;;CO)");
        AncestorPolicy.RequireTrusted(trustedParent,true);
        Denied(()=>AncestorPolicy.RequireTrusted(trustedParent,false));
        foreach(var unsafeMask in new[]{"0x2","0x10","0x40","0x100","0x10000","0x40000","0x80000","0x40000000","0x10000000"})
        {
            var unsafeParent=new RawSecurityDescriptor($"O:SYD:(A;;FA;;;SY)(D;;{unsafeMask};;;BU)(A;;{unsafeMask};;;BU)");
            Denied(()=>AncestorPolicy.RequireTrusted(unsafeParent,true));
        }
        Denied(()=>AncestorPolicy.RequireTrusted(new RawSecurityDescriptor("O:BUD:(A;;FA;;;SY)"),true));
        Denied(()=>AncestorPolicy.RequireTrusted(new RawSecurityDescriptor("O:SYD:NO_ACCESS_CONTROL"),true));
        var sid=identity.User!.Value;
        var expected=new RawSecurityDescriptor($"O:{sid}D:P(A;OICI;FA;;;{sid})");
        InputPolicy.RequireDescriptor(expected,expected);
        Denied(()=>InputPolicy.RequireDescriptor(new RawSecurityDescriptor($"O:{sid}D:(A;OICI;FA;;;{sid})"),expected));
        Denied(()=>InputPolicy.RequireDescriptor(new RawSecurityDescriptor($"O:{sid}D:P(A;OICI;FA;;;{sid})(A;OICI;FR;;;WD)"),expected));
        using var ms=new MemoryStream(new byte[]{1,2,3});
        var hash=Convert.ToHexString(SHA256.HashData(ms.ToArray()));
        InputPolicy.RequireHash(ms,hash,3);
        Denied(()=>InputPolicy.RequireHash(ms,new string('0',64),3));
        Denied(()=>InputPolicy.RequireHash(ms,hash,2));
        using var nonSeekable=new NonSeekable(new byte[]{1,2,3});
        Denied(()=>InputPolicy.RequireHash(nonSeekable,hash,3));
        using var tailStream=new MemoryStream(new byte[]{9,1,2,3});
        tailStream.Position=1;
        Denied(()=>InputPolicy.RequireHash(tailStream,hash,4));
        tailStream.Position=1;
        InputPolicy.RequireHash(tailStream,Convert.ToHexString(SHA256.HashData(tailStream.ToArray())),4);
        if(tailStream.Position!=0) throw new Exception("Successful hash must rewind.");
        var payload=new Dictionary<string,string>{
            ["IssuePilotSigner.exe"]=hash,["IssuePilotSigner.dll"]=hash,
            ["IssuePilotSigner.deps.json"]=hash,["IssuePilotSigner.runtimeconfig.json"]=hash,
            ["dispatcher-receipt.ps1"]="B701E5BEA85F3567D4985B8227E8734DCE7EFEC78491340AB447F312028065F9",
            ["dispatcher-signing-inbox.ps1"]="4DE222CA0909E0FA314ABA5AFBC63388900295548CBDEDD6C32F76A6199B4965",
            ["service-inbox-worker.ps1"]="9B9D213D549918315060F6892ACD2A43A605CFDA6EA099AB6737958199B171E0",
            ["service-runner.ps1"]="83EEABE5124839845D4D8414A832B8EBD92D738E7CA63D47BF61B2DF959F7BA7"
        };
        var runtime=Enumerable.Range(1,809).ToDictionary(n=>$"Modules/file{n}.dll",_=>hash);
        runtime["pwsh.exe"]="1d95a10b09d3d2de2afbd95b2094a7de1c4c7196381b73c4a47cb3338109861d";
        var manifest=System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(new{sourceCommit=InputPolicy.SourceCommit,files=payload,runtime});
        static string Digest(byte[] bytes)=>Convert.ToHexString(SHA256.HashData(bytes));
        if(DeploymentManifest.Parse(manifest,Digest(manifest)).Runtime.Count!=810) throw new Exception("Manifest shape.");
        Denied(()=>DeploymentManifest.Parse(manifest,new string('0',64)));
        var duplicate=System.Text.Encoding.UTF8.GetBytes("{\"sourceCommit\":\"x\",\"source\\u0043ommit\":\"y\"}");
        Denied(()=>DeploymentManifest.Parse(duplicate,Digest(duplicate)));
        runtime.Remove("Modules/file1.dll");runtime["modules/FILE2.dll"]=hash;
        var collision=System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(new{sourceCommit=InputPolicy.SourceCommit,files=payload,runtime});
        Denied(()=>DeploymentManifest.Parse(collision,Digest(collision)));
        static byte[] Zip(params (string Path,byte[] Bytes,int Attributes)[] entries)
        {
            using var buffer=new MemoryStream();
            using(var z=new System.IO.Compression.ZipArchive(buffer,System.IO.Compression.ZipArchiveMode.Create,true))
            {
                foreach(var e in entries)
                {
                    var entry=z.CreateEntry(e.Path);
                    entry.ExternalAttributes=e.Attributes;
                    using var item=entry.Open();item.Write(e.Bytes);
                }
            }
            return buffer.ToArray();
        }
        var archiveBytes=Zip(("a.bin",new byte[]{1,2,3},0),("Modules/b.bin",new byte[]{1,2,3},0));
        var expectedArchive=new Dictionary<string,string>{{"a.bin",hash},{"Modules/b.bin",hash}};
        using(var archive=VerifiedRuntimeArchive.Verify(new MemoryStream(archiveBytes),Digest(archiveBytes),expectedArchive,2,6))
        {
            if(!archive.ReadVerifiedEntry("Modules/b.bin").SequenceEqual(new byte[]{1,2,3}))
                throw new Exception("Archive bytes mismatch.");
            Denied(()=>archive.ReadVerifiedEntry("missing.bin"));
        }
        Denied(()=>VerifiedRuntimeArchive.Verify(new MemoryStream(archiveBytes),Digest(archiveBytes),expectedArchive,2,5));
        expectedArchive["Modules/b.bin"]=new string('0',64);
        Denied(()=>VerifiedRuntimeArchive.Verify(new MemoryStream(archiveBytes),Digest(archiveBytes),expectedArchive,2,6));
        var linked=Zip(("a.bin",new byte[]{1,2,3},unchecked((int)0xA0000000)));
        Denied(()=>VerifiedRuntimeArchive.Verify(new MemoryStream(linked),Digest(linked),new Dictionary<string,string>{{"a.bin",hash}},1,3));
        var traversal=Zip(("../escape",new byte[]{1,2,3},0));
        Denied(()=>VerifiedRuntimeArchive.Verify(new MemoryStream(traversal),Digest(traversal),new Dictionary<string,string>{{"../escape",hash}},1,3));
        var casing=Zip(("Modules/a.bin",new byte[]{1,2,3},0),("modules/b.bin",new byte[]{1,2,3},0));
        Denied(()=>VerifiedRuntimeArchive.Verify(new MemoryStream(casing),Digest(casing),
            new Dictionary<string,string>{{"Modules/a.bin",hash},{"modules/b.bin",hash}},2,6));
        // The test harness alone creates disposable ordinary files. The
        // linked CLI has no write or SCM APIs. Assert real read-only handles.
        var root=Path.Combine(Path.GetTempPath(),"IssuePilot-preflight-readonly-"+Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var file=Path.Combine(root,"source.bin");
        File.WriteAllBytes(file,new byte[]{1,2,3});
        Directory.CreateDirectory(Path.Combine(root,"existing-dir"));
        using(var parent=new PinnedDirectory(root))
        {
            parent.RequireVolumeFeatures();
            parent.RequireAbsentChild("missing.bin");
            Denied(()=>parent.RequireAbsentChild("source.bin"));
            Denied(()=>parent.RequireAbsentChild("existing-dir"));
            Denied(()=>Directory.Move(root,root+"-replacement"));
            using(var source=parent.OpenInput("source.bin"))
            {
                InputPolicy.RequireHash(source,hash,3);
                Denied(()=>File.Move(file,Path.Combine(root,"renamed.bin")));
            }
            if(!CreateHardLinkW(Path.Combine(root,"linked.bin"),file,IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(),"Disposable hardlink fixture unavailable.");
            Denied(()=>{using var _=parent.OpenInput("source.bin");});
        }
        var disposed=new PinnedDirectory(root);
        disposed.Dispose();
        Denied(()=>{using var _=disposed.OpenInput("source.bin");});
        string link=Path.Combine(root,"symlink-dir");
        bool linkedDir=false;
        try{Directory.CreateSymbolicLink(link,Path.Combine(root,"existing-dir"));linkedDir=true;}
        catch(UnauthorizedAccessException){Console.WriteLine("Actual symlink fixture unavailable; no qualification claimed.");}
        catch(IOException){Console.WriteLine("Actual symlink fixture unavailable; no qualification claimed.");}
        if(linkedDir)
        {
            Denied(()=>{using var _=new PinnedDirectory(link);});
            Console.WriteLine("Actual directory symlink rejection passed.");
        }
        Console.WriteLine("Read-only manifest, archive, policy and native held input fixtures passed.");
    }
    private static void RequireReadOnlyImports()
    {
        var assembly=typeof(PinnedDirectory).Assembly;
        if(assembly.GetReferencedAssemblies().Any(a=>a.Name=="IssuePilotSignerInstaller"))
            throw new Exception("Installer DLL linked.");
        var allowed=new HashSet<string>(StringComparer.Ordinal)
        {
            "NtCreateFile","RtlNtStatusToDosError","CreateFileW","GetFileInformationByHandleEx","GetDriveTypeW",
            "GetVolumeInformationByHandleW","GetFileInformationByHandle","GetFinalPathNameByHandleW","GetSecurityInfo",
            "GetSecurityDescriptorLength","LocalFree","WinVerifyTrust","WTHelperProvDataFromStateData",
            "WTHelperGetProvSignerFromChain","WTHelperGetProvCertFromChain","CertGetNameStringW","GetTokenInformation",
            "IsTokenRestricted","SHGetKnownFolderPath"
        };
        var denied=new HashSet<string>(StringComparer.Ordinal)
        {
            "CreateChild","CreateRelativeFile","CreateRelativeDirectory","WriteVerifiedNewFile","TightenDacl",
            "SetSecurityInfo","CreateServiceW","OpenSCManagerW"
        };
        foreach(var type in assembly.GetTypes())
        {
            if(type.Name is "NativeServiceControl" or "ServiceRegistration" or "PayloadStaging")
                throw new Exception("Installer source linked.");
            foreach(var method in type.GetMethods(System.Reflection.BindingFlags.Public|System.Reflection.BindingFlags.NonPublic|
                System.Reflection.BindingFlags.Static|System.Reflection.BindingFlags.Instance|System.Reflection.BindingFlags.DeclaredOnly))
            {
                if(denied.Contains(method.Name))throw new Exception("Mutation method linked.");
                if((method.Attributes&System.Reflection.MethodAttributes.PinvokeImpl)!=0 && !allowed.Contains(method.Name))
                    throw new Exception("Unexpected native import.");
            }
        }
    }
}
