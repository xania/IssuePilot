namespace IssuePilot.SignerInstaller;

internal sealed class QualifiedPayload:IDisposable
{
    private const long MaxPayloadFile=32L*1024*1024, MaxPayloadTotal=128L*1024*1024;
    private readonly Dictionary<string,FileStream> streams;
    private readonly PinnedDirectory package;
    internal IReadOnlyDictionary<string,string> Hashes{get;}
    private QualifiedPayload(PinnedDirectory package,Dictionary<string,FileStream> streams,Dictionary<string,string> hashes)
    {
        this.package=package;this.streams=streams;
        Hashes=new System.Collections.ObjectModel.ReadOnlyDictionary<string,string>(hashes);
    }
    internal static QualifiedPayload Open(PinnedDirectory package,IReadOnlyDictionary<string,string> expected)
    {
        if(expected.Count is <=0 or >8)throw new InvalidDataException("Payload count invalid.");
        var hashes=new Dictionary<string,string>(expected,StringComparer.Ordinal);
        var streams=new Dictionary<string,FileStream>(StringComparer.Ordinal);
        try
        {
            long total=0;
            foreach(var (name,hash) in hashes)
            {
                var source=package.OpenInput(name);
                streams.Add(name,source);
                InputPolicy.RequireHash(source,hash,MaxPayloadFile);
                if(source.Length>MaxPayloadTotal-total)throw new InvalidDataException("Payload total exceeded.");
                total+=source.Length;
            }
            return new QualifiedPayload(package,streams,hashes);
        }
        catch{foreach(var source in streams.Values)source.Dispose();throw;}
    }
    internal void Revalidate()
    {
        package.AssertPinned();
        foreach(var (name,hash) in Hashes)
        {
            Native.AssertPath(streams[name].SafeFileHandle,Path.Combine(package.PathName,name),false);
            InputPolicy.RequireHash(streams[name],hash,MaxPayloadFile);
        }
        package.AssertPinned();
    }
    public void Dispose(){foreach(var stream in streams.Values)stream.Dispose();}
}
