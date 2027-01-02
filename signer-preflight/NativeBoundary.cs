using Microsoft.Win32.SafeHandles;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Text;

[assembly:DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace IssuePilot.SignerInstaller;

// This boundary is deliberately a library with no operator entry point.
// Native qualification of exact Windows semantics precedes SCM integration.
public static class InputPolicy
{
    public const string SourceCommit = "b687bd0cc3081e31f2e981491ced79aedb837228";
    public const string RuntimeZipSha256 = "8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48";
    public const int RuntimeFiles = 810;
    public const long RuntimeBytes = 268705113;

    public static string LocalPath(string path)
    {
        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] != '\\'
            || path.Contains('/') || path.Contains(':', 2) || path.StartsWith(@"\\", StringComparison.Ordinal))
            throw new InvalidDataException("Only an explicit ordinary drive path is allowed.");
        var canonical = Path.GetFullPath(path);
        if (!string.Equals(canonical, path, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Path must already be canonical.");
        foreach (var part in path[3..].Split('\\', StringSplitOptions.RemoveEmptyEntries))
            ValidateName(part);
        return canonical;
    }
    private static bool Contains(this string value, char c, int start) => value.IndexOf(c,start) >= 0;

    public static string ArchivePath(string path)
    {
        if (string.IsNullOrEmpty(path) || path.Contains('\\') || path.Contains(':') || path.StartsWith('/'))
            throw new InvalidDataException("Invalid archive path.");
        foreach (var part in path.Split('/')) ValidateName(part);
        return path;
    }
    private static void ValidateName(string part)
    {
        if (part.Length == 0 || part is "." or ".." || part.EndsWith('.') || part.EndsWith(' ')
            || part.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0)
            throw new InvalidDataException("Ambiguous Windows path component.");
        var stem = part.Split('.')[0].ToUpperInvariant();
        if (stem is "CON" or "PRN" or "AUX" or "NUL" || stem.Length == 4 &&
            (stem.StartsWith("COM",StringComparison.Ordinal) || stem.StartsWith("LPT",StringComparison.Ordinal))
            && (char.IsDigit(stem[3]) || stem[3] is '¹' or '²' or '³'))
            throw new InvalidDataException("Device path component.");
    }
    public static void RequireFileIdentity(bool reparse, bool directory, uint links)
    {
        if (reparse || directory || links != 1) throw new InvalidDataException("Input must be a plain single-link file.");
    }
    public static void RequireDescriptor(RawSecurityDescriptor actual, RawSecurityDescriptor expected)
    {
        if (actual.Owner is null || expected.Owner is null || !actual.Owner.Equals(expected.Owner) ||
            (actual.ControlFlags & (ControlFlags.DiscretionaryAclPresent | ControlFlags.DiscretionaryAclProtected)) !=
                (ControlFlags.DiscretionaryAclPresent | ControlFlags.DiscretionaryAclProtected) ||
            actual.DiscretionaryAcl is null || expected.DiscretionaryAcl is null)
            throw new InvalidDataException("Directory owner or protected DACL mismatch.");
        static byte[] Bytes(RawAcl acl) { var bytes = new byte[acl.BinaryLength]; acl.GetBinaryForm(bytes,0); return bytes; }
        if (!Bytes(actual.DiscretionaryAcl).AsSpan().SequenceEqual(Bytes(expected.DiscretionaryAcl)))
            throw new InvalidDataException("Raw DACL differs from the explicit installation descriptor.");
    }
    public static void RequireHash(Stream input, string hash, long maxBytes)
    {
        if (!input.CanSeek || !input.CanRead || hash.Length != 64 || !hash.All(Uri.IsHexDigit) ||
            maxBytes < 0 || input.Length > maxBytes)
            throw new InvalidDataException("Invalid pinned digest, stream or size.");
        long expectedLength=input.Length;
        input.Position=0;
        using var digest=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var buffer=new byte[65536];
        long total=0;
        int count;
        while((count=input.Read(buffer,0,buffer.Length))!=0)
        {
            if(count>maxBytes-total || count>expectedLength-total)
                throw new InvalidDataException("Input grew beyond pinned size.");
            digest.AppendData(buffer,0,count);
            total+=count;
        }
        if(total!=expectedLength || input.Length!=expectedLength ||
            !Convert.ToHexString(digest.GetHashAndReset()).Equals(hash,StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Pinned digest or length mismatch.");
        input.Position=0;
    }
}

public sealed class PinnedDirectory : IDisposable
{
    private readonly List<SafeFileHandle> ancestors = new();
    private readonly List<Native.FileIdentity> identities = new();
    private readonly object lifetime = new();
    private bool disposed;
    public string PathName { get; }

    // Retain every ancestor handle without FILE_SHARE_DELETE. There is no
    // fallback after sharing violation, reparse point, or ambiguous final path.
    public PinnedDirectory(string path)
    {
        PathName = InputPolicy.LocalPath(path);
        try
        {
            var root = Path.GetPathRoot(PathName)!;
            var current = root;
            AddHandle(Native.OpenDirectory(current));
            foreach (var part in PathName[root.Length..].Split('\\',StringSplitOptions.RemoveEmptyEntries))
            {
                current = Path.Combine(current, part);
            AddHandle(Native.OpenDirectory(current));
            }
        }
        catch { Dispose(); throw; }
    }
    private void AddHandle(SafeFileHandle handle)
    {
        try
        {
            var identity=Native.GetIdentity(handle);
            if(identities.Count!=0 && identities[0].Volume!=identity.Volume)
                throw new InvalidDataException("Ancestor crosses a volume boundary.");
            ancestors.Add(handle);
            identities.Add(identity);
        }
        catch{handle.Dispose();throw;}
    }
    public void AssertPinned()
    {
        lock(lifetime) AssertPinnedCore();
    }
    private void AssertPinnedCore()
    {
        ObjectDisposedException.ThrowIf(disposed,this);
        var root=Path.GetPathRoot(PathName)!;
        var current=root;
        int index=0;
        Native.AssertPath(ancestors[index],current,true);
        if(Native.GetIdentity(ancestors[index])!=identities[index]) throw new InvalidDataException("Held ancestor identity changed.");
        index++;
        foreach(var part in PathName[root.Length..].Split('\\',StringSplitOptions.RemoveEmptyEntries))
        {
            current=Path.Combine(current,part);
            Native.AssertPath(ancestors[index],current,true);
        if(Native.GetIdentity(ancestors[index])!=identities[index]) throw new InvalidDataException("Held ancestor identity changed.");
        index++;
        }
        if (index!=ancestors.Count) throw new InvalidDataException("Ancestor handle set mismatch.");
    }
    // Final exact inventory on the held directory handle; no path enumeration.
    internal void RequireInventory(IReadOnlyDictionary<string,bool> expected)
    {
        lock(lifetime)
        {
            AssertPinned();
            var actual=Native.ReadInventory(ancestors[^1],expected.Count);
            if(actual.Count!=expected.Count || actual.Any(item=>!expected.TryGetValue(item.Key,out bool directory) || directory!=item.Value))
                throw new InvalidDataException("Protected directory inventory differs.");
            AssertPinned();
        }
    }
    internal void RequireAbsentChild(string leaf)
    {
        lock(lifetime)
        {
            AssertPinned();
            if(InputPolicy.ArchivePath(leaf)!=leaf || leaf.Contains('/'))
                throw new InvalidDataException("One plain child leaf required.");
            try
            {
                using var existing=Native.OpenRelativeFile(ancestors[^1],leaf,Path.Combine(PathName,leaf));
                throw new InvalidDataException("Fixed child already exists.");
            }
            catch(Win32Exception error) when(error.NativeErrorCode==2)
            {
                // Only exact relative file-not-found is absence. Access
                // denied, directory, reparse and ambiguous path errors stop.
            }
            AssertPinned();
        }
    }
    internal void RequireVolumeFeatures()
    {
        lock(lifetime)
        {
            AssertPinned();
            Native.RequireFixedNtfs(ancestors[^1],Path.GetPathRoot(PathName)!);
        }
    }
    internal void RequireHeldDescriptor(RawSecurityDescriptor expected)
    {
        lock(lifetime){AssertPinned();InputPolicy.RequireDescriptor(Native.ReadDescriptor(ancestors[^1]),expected);}
    }
    internal void VerifyExistingFile(string leaf,string hash,long maxBytes,RawSecurityDescriptor descriptor)
    {
        lock(lifetime)
        {
            using var input=OpenInputCore(leaf);
            InputPolicy.RequireDescriptor(Native.ReadDescriptor(input.SafeFileHandle),descriptor);
            InputPolicy.RequireHash(input,hash,maxBytes);
            Native.AssertPath(input.SafeFileHandle,Path.Combine(PathName,leaf),false);
            AssertPinned();
        }
    }
    // Read only, deliberately internal pending operator qualification.
    // Not a generic caller-controlled trusted-path exemption.
    internal void AssertFixedSystemParent()
    {
        lock(lifetime)
        {
            AssertPinned();
            var programFiles=Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            var programData=Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);
            if(!PathName.Equals(programFiles,StringComparison.OrdinalIgnoreCase) &&
               !PathName.Equals(programData,StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Not a fixed system installation parent.");
            var root=Path.GetPathRoot(PathName)!;
            var path=root;
            for(int i=0;i<ancestors.Count;i++)
            {
                if(i!=0)
                {
                    var parts=PathName[root.Length..].Split('\\',StringSplitOptions.RemoveEmptyEntries);
                    path=Path.Combine(path,parts[i-1]);
                }
                bool permitCreate=path.Equals(root,StringComparison.OrdinalIgnoreCase) ||
                    path.Equals(programData,StringComparison.OrdinalIgnoreCase);
                AncestorPolicy.RequireTrusted(Native.ReadDescriptor(ancestors[i]),permitCreate);
            }
            AssertPinned();
        }
    }
    public FileStream OpenInput(string leaf)
    {
        lock(lifetime) return OpenInputCore(leaf);
    }
    private FileStream OpenInputCore(string leaf)
    {
        if (leaf != InputPolicy.ArchivePath(leaf) || leaf.Contains('/'))
            throw new InvalidDataException("One plain child name required.");
        AssertPinned();
        var h = Native.OpenRelativeFile(ancestors[^1],leaf,Path.Combine(PathName,leaf));
        try { AssertPinned(); return new FileStream(h,FileAccess.Read); }
        catch { h.Dispose(); throw; }
    }
    public void Dispose()
    {
        lock(lifetime)
        {
            if(disposed) return;
            disposed=true;
            for (int i=ancestors.Count-1; i>=0; --i) ancestors[i].Dispose();
            ancestors.Clear();
            identities.Clear();
        }
    }
}

internal static class Native
{
    private const uint ReadAttributes=0x80,ReadControl=0x20000;
    private const uint Directory=0x10, Reparse=0x400;
    [StructLayout(LayoutKind.Sequential)]
    private struct FileInformation
    {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
        public uint Volume, SizeHigh,SizeLow,Links,IndexHigh,IndexLow;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct UnicodeString
    {
        internal ushort Length,MaximumLength;
        internal IntPtr Buffer;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct ObjectAttributes
    {
        internal int Length;
        internal IntPtr RootDirectory,ObjectName;
        internal uint Attributes;
        internal IntPtr SecurityDescriptor,SecurityQualityOfService;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct IoStatusBlock
    {
        internal IntPtr Status,Information;
    }
    [DllImport("ntdll.dll")]
    private static extern int NtCreateFile(out SafeFileHandle file,uint access,ref ObjectAttributes attributes,
        out IoStatusBlock status,IntPtr allocationSize,uint fileAttributes,uint share,uint disposition,
        uint options,IntPtr eaBuffer,uint eaLength);
    [DllImport("ntdll.dll")]
    private static extern uint RtlNtStatusToDosError(int status);
    // The separately built operator preflight can only open a held relative
    // input. No disposition/access/security descriptor parameters.
    internal static SafeFileHandle OpenRelativeFile(SafeFileHandle root,string leaf,string expectedPath)
    {
        var name=Marshal.StringToHGlobalUni(leaf);
        var unicodePointer=Marshal.AllocHGlobal(Marshal.SizeOf<UnicodeString>());
        try
        {
            var u=new UnicodeString{Length=checked((ushort)(leaf.Length*2)),MaximumLength=checked((ushort)((leaf.Length+1)*2)),Buffer=name};
            Marshal.StructureToPtr(u,unicodePointer,false);
            bool added=false;
            try
            {
                root.DangerousAddRef(ref added);
                var attributes=new ObjectAttributes{Length=Marshal.SizeOf<ObjectAttributes>(),
                    RootDirectory=root.DangerousGetHandle(),ObjectName=unicodePointer,Attributes=0x1040};
                int status=NtCreateFile(out var file,0x80100000,ref attributes,out _,IntPtr.Zero,0x80,1,1,
                    0x00200060,IntPtr.Zero,0);
                if(status!=0){file?.Dispose();throw new Win32Exception((int)RtlNtStatusToDosError(status),"Held relative read-only input");}
                try
                {
                    if(GetIdentity(file).Volume!=GetIdentity(root).Volume)throw new InvalidDataException("Input crosses volume.");
                    AssertPath(file,expectedPath,false);return file;
                }
                catch{file.Dispose();throw;}
            }
            finally{if(added)root.DangerousRelease();}
        }
        finally{Marshal.FreeHGlobal(unicodePointer);Marshal.FreeHGlobal(name);}
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true, ExactSpelling=true)]
    private static extern SafeFileHandle CreateFileW(string path,uint access,uint share,IntPtr security,uint disposition,uint flags,IntPtr template);
    // FILE_FULL_DIR_INFO, no path-based directory enumeration. Restart
    // cursor on first read, then continue; reject unknown/malformed records.
    [DllImport("kernel32.dll",SetLastError=true)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle,int infoClass,IntPtr buffer,uint size);
    internal static Dictionary<string,bool> ReadInventory(SafeFileHandle handle,int maximumEntries)
    {
        if(maximumEntries<0 || maximumEntries>4096) throw new InvalidDataException("Inventory bound invalid.");
        const int capacity=65536, header=68;
        var buffer=Marshal.AllocHGlobal(capacity);
        var result=new Dictionary<string,bool>(StringComparer.Ordinal);
        var names=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try
        {
            bool restart=true;
            for(int batches=0;batches<=maximumEntries+2;batches++)
            {
                if(!GetFileInformationByHandleEx(handle,restart?15:14,buffer,capacity))
                {
                    int error=Marshal.GetLastWin32Error();
                    if(error==18) return result;
                    throw new Win32Exception(error,"Enumerate held directory");
                }
                restart=false;
                int offset=0;
                while(true)
                {
                    if(offset<0 || offset>capacity-header) throw new InvalidDataException("Malformed inventory record.");
                    int next=Marshal.ReadInt32(buffer,offset);
                    uint attrs=unchecked((uint)Marshal.ReadInt32(buffer,offset+56));
                    int nameBytes=Marshal.ReadInt32(buffer,offset+60);
                    int bound=next==0?capacity-offset:next;
                    if(bound<header || bound>capacity-offset || nameBytes<=0 || (nameBytes&1)!=0 || nameBytes>bound-header)
                        throw new InvalidDataException("Malformed inventory name.");
                    var bytes=new byte[nameBytes];
                    Marshal.Copy(IntPtr.Add(buffer,offset+header),bytes,0,nameBytes);
                    string name=new UnicodeEncoding(false,false,true).GetString(bytes);
                    if(name is not ("." or ".."))
                    {
                        if(InputPolicy.ArchivePath(name)!=name || name.Contains('/') || (attrs&Reparse)!=0 ||
                            !names.Add(name) || result.Count>=maximumEntries)
                            throw new InvalidDataException("Unexpected, linked or duplicate inventory entry.");
                        result.Add(name,(attrs&Directory)!=0);
                    }
                    if(next==0)break;
                    if((next&7)!=0) throw new InvalidDataException("Misaligned inventory record.");
                    offset+=next;
                }
            }
            throw new InvalidDataException("Inventory enumeration did not terminate.");
        }
        finally{Marshal.FreeHGlobal(buffer);}
    }
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern uint GetDriveTypeW(string root);
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true,ExactSpelling=true)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetVolumeInformationByHandleW(SafeFileHandle file,StringBuilder? volume,uint volumeSize,
        out uint serial,out uint componentLength,out uint flags,StringBuilder fs,uint fsSize);
    internal static void RequireFixedNtfs(SafeFileHandle handle,string root)
    {
        var fs=new StringBuilder(64);
        if(!GetVolumeInformationByHandleW(handle,null,0,out _,out _,out uint flags,fs,(uint)fs.Capacity))
            throw Error("Query fixed held volume features");
        OperatorPreflightPolicy.RequireVolume(GetDriveTypeW(root),fs.ToString(),flags);
    }
    internal readonly record struct FileIdentity(ulong Volume,ulong Low,ulong High);
    [StructLayout(LayoutKind.Sequential)]
    private struct FileIdInfo { internal ulong Volume,Low,High; }
    [DllImport("kernel32.dll",SetLastError=true)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle,int infoClass,out FileIdInfo info,uint size);
    internal static FileIdentity GetIdentity(SafeFileHandle handle)
    {
        if(!GetFileInformationByHandleEx(handle,18,out var info,(uint)Marshal.SizeOf<FileIdInfo>()))
            throw Error("Read held FileIdInfo");
        if(info.Low==0 && info.High==0) throw new InvalidDataException("Unavailable stable file identity.");
        return new(info.Volume,info.Low,info.High);
    }
    [DllImport("kernel32.dll", SetLastError=true)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle handle,out FileInformation info);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode,SetLastError=true,ExactSpelling=true)]
    private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle,StringBuilder path,uint length,uint flags);
    [DllImport("advapi32.dll")]
    private static extern uint GetSecurityInfo(SafeFileHandle handle,uint objectType,uint flags,out IntPtr owner,out IntPtr group,out IntPtr dacl,out IntPtr sacl,out IntPtr descriptor);
    [DllImport("advapi32.dll")]
    private static extern uint GetSecurityDescriptorLength(IntPtr descriptor);
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr pointer);
    internal static Win32Exception Error(string operation) => new(Marshal.GetLastWin32Error(),operation);
    internal static RawSecurityDescriptor ReadDescriptor(SafeFileHandle handle)
    {
        uint result=GetSecurityInfo(handle,1,5,out _,out _,out _,out _,out var pointer);
        if (result != 0) throw new Win32Exception((int)result,"Read held directory descriptor");
        try
        {
            uint length=GetSecurityDescriptorLength(pointer);
            if (length is 0 or >65536) throw new InvalidDataException("Unexpected security descriptor length.");
            var bytes=new byte[length]; Marshal.Copy(pointer,bytes,0,(int)length);
            return new RawSecurityDescriptor(bytes,0);
        }
        finally { LocalFree(pointer); }
    }
    private static SafeFileHandle Verify(SafeFileHandle h,string path,bool directory)
    {
        if (h.IsInvalid) { h.Dispose(); throw Error("Open pinned path"); }
        try
        {
            AssertPath(h,path,directory);
            return h;
        }
        catch { h.Dispose(); throw; }
    }
    internal static void AssertPath(SafeFileHandle h,string path,bool directory)
    {
            if (!GetFileInformationByHandle(h,out var info)) throw Error("Query pinned file identity");
            if (directory)
            {
                if ((info.Attributes & (Directory|Reparse)) != Directory) throw new InvalidDataException("Directory reparse/type mismatch.");
            }
            else InputPolicy.RequireFileIdentity((info.Attributes & Reparse)!=0,(info.Attributes & Directory)!=0,info.Links);
            var target=new StringBuilder(32768);
            uint count=GetFinalPathNameByHandleW(h,target,(uint)target.Capacity,0);
            if (count==0 || count >= target.Capacity ||
                !target.ToString().Equals(@"\\?\"+path,StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Held path does not resolve to the exact expected ordinary path.");
    }
    internal static SafeFileHandle OpenDirectory(string path) =>
        Verify(CreateFileW(path,ReadAttributes|ReadControl|0x1,3,IntPtr.Zero,3,0x02200000,IntPtr.Zero),path,true);

}
