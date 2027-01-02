using System.Text.Json;
using System.Security.Cryptography;

namespace IssuePilot.SignerInstaller;

// The package compiler is intentionally not part of the elevated process.
// An independently reviewed build must supply a manifest digest out-of-band.
public sealed class DeploymentManifest
{
    public IReadOnlyDictionary<string,string> Payload { get; }
    public IReadOnlyDictionary<string,string> Runtime { get; }
    private DeploymentManifest(IReadOnlyDictionary<string,string> payload,IReadOnlyDictionary<string,string> runtime)
    {
        Payload=payload;Runtime=runtime;
    }
    private static readonly Dictionary<string,string> ScriptHashes = new(StringComparer.Ordinal)
    {
        ["dispatcher-receipt.ps1"]="B701E5BEA85F3567D4985B8227E8734DCE7EFEC78491340AB447F312028065F9",
        ["dispatcher-signing-inbox.ps1"]="4DE222CA0909E0FA314ABA5AFBC63388900295548CBDEDD6C32F76A6199B4965",
        ["service-inbox-worker.ps1"]="9B9D213D549918315060F6892ACD2A43A605CFDA6EA099AB6737958199B171E0",
        ["service-runner.ps1"]="83EEABE5124839845D4D8414A832B8EBD92D738E7CA63D47BF61B2DF959F7BA7"
    };
    private static readonly HashSet<string> Names = new(ScriptHashes.Keys.Concat(new[]{
        "IssuePilotSigner.exe","IssuePilotSigner.dll","IssuePilotSigner.deps.json","IssuePilotSigner.runtimeconfig.json"
    }),StringComparer.Ordinal);

    public static DeploymentManifest Parse(byte[] bytes,string expectedDigest)
    {
        // Snapshot caller bytes so digest and parsing operate on the same immutable copy.
        if(bytes.Length>262144)throw new InvalidDataException("Manifest size exceeded.");
        bytes=(byte[])bytes.Clone();
        using(var input=new MemoryStream(bytes,false))
            InputPolicy.RequireHash(input,expectedDigest,262144);
        using var document=JsonDocument.Parse(bytes,new JsonDocumentOptions{MaxDepth=4});
        var root=ReadFields(document.RootElement);
        if(root.Count!=3 || !root.TryGetValue("sourceCommit",out var commit) ||
            commit.ValueKind!=JsonValueKind.String || commit.GetString()!=InputPolicy.SourceCommit ||
            !root.TryGetValue("files",out var files) || !root.TryGetValue("runtime",out var runtime))
            throw new InvalidDataException("Unexpected manifest shape or source commit.");
        var payload=ReadHashes(files);
        if(!Names.SetEquals(payload.Keys)) throw new InvalidDataException("Unexpected host package.");
        foreach(var (name,hash) in ScriptHashes)
            if(!payload[name].Equals(hash,StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Reviewed script hash mismatch.");
        var runtimeHashes=ReadHashes(runtime);
        if(runtimeHashes.Count!=InputPolicy.RuntimeFiles ||
           !runtimeHashes.TryGetValue("pwsh.exe",out var pwsh) ||
           !pwsh.Equals("1d95a10b09d3d2de2afbd95b2094a7de1c4c7196381b73c4a47cb3338109861d",StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Unexpected official runtime manifest.");
        var unique=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach(var path in runtimeHashes.Keys)
        {
            InputPolicy.ArchivePath(path);
            if(!unique.Add(path)) throw new InvalidDataException("Case-colliding archive paths.");
        }
        // Reject conflicting file/directory shapes before filesystem access.
        foreach(var path in runtimeHashes.Keys)
        {
            int sep=path.IndexOf('/');
            while(sep>=0)
            {
                if(unique.Contains(path[..sep])) throw new InvalidDataException("Archive file/directory conflict.");
                sep=path.IndexOf('/',sep+1);
            }
        }
        return new(new System.Collections.ObjectModel.ReadOnlyDictionary<string,string>(payload),
            new System.Collections.ObjectModel.ReadOnlyDictionary<string,string>(runtimeHashes));
    }
    private static Dictionary<string,JsonElement> ReadFields(JsonElement element)
    {
        if(element.ValueKind!=JsonValueKind.Object) throw new InvalidDataException("Expected object.");
        var fields=new Dictionary<string,JsonElement>(StringComparer.Ordinal);
        foreach(var field in element.EnumerateObject())
            if(!fields.TryAdd(field.Name,field.Value)) throw new InvalidDataException("Duplicate decoded JSON field.");
        return fields;
    }
    private static Dictionary<string,string> ReadHashes(JsonElement element)
    {
        var result=new Dictionary<string,string>(StringComparer.Ordinal);
        foreach(var (name,value) in ReadFields(element))
        {
            var hash=value.ValueKind==JsonValueKind.String?value.GetString():null;
            if(hash is null || hash.Length!=64 || !hash.All(Uri.IsHexDigit)) throw new InvalidDataException("Invalid file digest.");
            result.Add(name,hash);
        }
        return result;
    }
}
