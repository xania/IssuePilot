using System.IO.Compression;
using System.Security.Cryptography;
using System.Runtime.CompilerServices;

[assembly:InternalsVisibleTo("NativeBoundaryTests")]
namespace IssuePilot.SignerInstaller;

// Read-only archive qualification. No extraction, filesystem writes or SCM.
// The public entry point accepts only the reviewed official archive digest,
// footprint and a held non-reparse, single-link file opened read-only.
public sealed class VerifiedRuntimeArchive : IDisposable
{
    private readonly Stream source;
    private readonly ZipArchive archive;
    private string? pinnedPath;
    private bool disposed;
    private readonly Dictionary<string,(ZipArchiveEntry Entry,string Hash)> files;
    private const long MaxEntryBytes=128L*1024*1024;
    private const long MaxZipBytes=512L*1024*1024;

    private VerifiedRuntimeArchive(Stream source,ZipArchive archive,
        Dictionary<string,(ZipArchiveEntry Entry,string Hash)> files)
    {
        this.source=source;this.archive=archive;this.files=files;
    }
    public static VerifiedRuntimeArchive OpenOfficial(PinnedDirectory directory,string leaf,DeploymentManifest manifest)
    {
        var result=Verify(directory.OpenInput(leaf),InputPolicy.RuntimeZipSha256,
            manifest.Runtime,InputPolicy.RuntimeFiles,InputPolicy.RuntimeBytes);
        try
        {
            result.pinnedPath=Path.Combine(directory.PathName,leaf);
            result.AssertSource();
            return result;
        }
        catch{result.Dispose();throw;}
    }
    // Test-only policy entry is internal; no configurable archive digest
    // is accepted by the operator-facing method.
    internal static VerifiedRuntimeArchive Verify(Stream source,string zipHash,
        IReadOnlyDictionary<string,string> expected,int expectedFiles,long expectedBytes)
    {
        ZipArchive? archive=null;
        try
        {
            InputPolicy.RequireHash(source,zipHash,MaxZipBytes);
            if(expectedFiles<=0 || expectedFiles>InputPolicy.RuntimeFiles ||
                expectedBytes<0 || expectedBytes>InputPolicy.RuntimeBytes || expected.Count!=expectedFiles)
                throw new InvalidDataException("Unexpected runtime footprint.");
            archive=new ZipArchive(source,ZipArchiveMode.Read,true);
            if(archive.Entries.Count>4096) throw new InvalidDataException("Archive entry cap exceeded.");
            var files=new Dictionary<string,(ZipArchiveEntry,string)>(StringComparer.Ordinal);
            var unique=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var explicitDirectories=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var directorySpellings=new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
            long total=0;
            foreach(var entry in archive.Entries)
            {
                var raw=entry.FullName;
                bool directory=raw.EndsWith('/');
                var name=InputPolicy.ArchivePath(directory?raw[..^1]:raw);
                uint attrs=unchecked((uint)entry.ExternalAttributes);
                uint unixType=(attrs>>16)&0xF000;
                if((attrs&0x400)!=0 || unixType!=0 && unixType!=(directory?0x4000u:0x8000u)
                    || !unique.Add(name))
                    throw new InvalidDataException("Linked, ambiguous or duplicate archive entry.");
                int separator=name.IndexOf('/');
                while(separator>=0)
                {
                    CheckDirectorySpelling(name[..separator]);
                    separator=name.IndexOf('/',separator+1);
                }
                if(directory)
                {
                    CheckDirectorySpelling(name);
                    if(entry.Length!=0 || !explicitDirectories.Add(name))
                        throw new InvalidDataException("Invalid directory entry.");
                    continue;
                }
                if(!expected.TryGetValue(name,out var hash) || hash.Length!=64 || !hash.All(Uri.IsHexDigit)
                    || entry.Length<0 || entry.Length>MaxEntryBytes || entry.Length>expectedBytes-total)
                    throw new InvalidDataException("Archive entry or size mismatch.");
                total+=entry.Length;
                files.Add(name,(entry,hash));
            }
            void CheckDirectorySpelling(string path)
            {
                if(directorySpellings.TryGetValue(path,out var known) && known!=path)
                    throw new InvalidDataException("Inconsistent case spelling of archive directory.");
                directorySpellings.TryAdd(path,path);
            }
            if(files.Count!=expectedFiles || total!=expectedBytes)
                throw new InvalidDataException("Archive footprint mismatch.");
            var fileNames=new HashSet<string>(files.Keys,StringComparer.OrdinalIgnoreCase);
            foreach(var path in unique)
            {
                int sep=path.IndexOf('/');
                while(sep>=0)
                {
                    if(fileNames.Contains(path[..sep])) throw new InvalidDataException("Archive file/dir collision.");
                    sep=path.IndexOf('/',sep+1);
                }
            }
            // No caller receives a usable archive until EVERY file has been
            // streamed and its exact length and SHA256 checked.
            foreach(var (entry,hash) in files.Values)
                ReadEntry(entry,hash,null);
            return new VerifiedRuntimeArchive(source,archive,files);
        }
        catch{archive?.Dispose();source.Dispose();throw;}
    }
    internal IReadOnlyDictionary<string,string> Inventory
    {
        get
        {
            AssertSource();
            return new System.Collections.ObjectModel.ReadOnlyDictionary<string,string>(
                files.ToDictionary(pair=>pair.Key,pair=>pair.Value.Hash,StringComparer.Ordinal));
        }
    }
    private void AssertSource()
    {
        ObjectDisposedException.ThrowIf(disposed,this);
        if(pinnedPath is not null)
            Native.AssertPath(((FileStream)source).SafeFileHandle,pinnedPath,false);
    }
    public byte[] ReadVerifiedEntry(string name)
    {
        AssertSource();
        InputPolicy.ArchivePath(name);
        if(!files.TryGetValue(name,out var file)) throw new InvalidDataException("Unenrolled archive entry.");
        using var buffer=new MemoryStream(checked((int)file.Entry.Length));
        ReadEntry(file.Entry,file.Hash,buffer);
        AssertSource();
        return buffer.ToArray();
    }
    private static void ReadEntry(ZipArchiveEntry entry,string expectedHash,Stream? result)
    {
        using var input=entry.Open();
        using var digest=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var buffer=new byte[65536];
        long total=0;
        int count;
        while((count=input.Read(buffer,0,buffer.Length))!=0)
        {
            if(count>entry.Length-total || count>MaxEntryBytes-total)
                throw new InvalidDataException("Inflated ZIP entry exceeds declared size.");
            digest.AppendData(buffer,0,count);
            result?.Write(buffer,0,count);
            total+=count;
        }
        if(total!=entry.Length || !Convert.ToHexString(digest.GetHashAndReset()).Equals(expectedHash,StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("ZIP entry digest or length mismatch.");
    }
    public void Dispose(){if(disposed)return;disposed=true;archive.Dispose();source.Dispose();}
}
