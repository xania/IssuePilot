using System.Text.Json;
using IssuePilot.SignerInstaller;

// One bounded JSON result; no paths, SIDs, exception detail or secret values.
// No attempt to elevate, no installer/SCM link or native write capability.
internal static class Program
{
    private static int Main(string[] args)
    {
        string[] names={"--operator-sid","--package-directory","--manifest-sha256",
            "--archive-directory","--archive-leaf","--extracted-runtime-directory"};
        if(args.Length!=names.Length*2)
            return Error("arguments");
        for(int i=0;i<names.Length;i++)
            if(args[2*i]!=names[i] || args[2*i+1].Length is 0 or >4096)
                return Error("arguments");
        try
        {
            var report=OperatorPreflight.Run(args[1],args[3],args[5],args[7],args[9],args[11]);
            var value=new{ok=true,sourceCommit=report.SourceCommit,manifestSha256=report.ManifestSha256,
                runtimeZipSha256=report.RuntimeZipSha256,pwshSha256=report.PwshSha256,
                payloadFiles=report.PayloadFiles,runtimeFiles=report.RuntimeFiles,
                exactOperator=report.ExactOperator,fixedParents=report.FixedParents,publisherVerified=report.PublisherVerified,
                noInstallerMutation=report.NoInstallerMutation};
            Console.WriteLine(JsonSerializer.Serialize(value));
            return 0;
        }
        catch(OperatorPreflight.Failure ex){return Error(ex.Stage);}
        catch(Exception){return Error("unexpected");}
    }
    private static int Error(string stage)
    {
        Console.WriteLine(JsonSerializer.Serialize(new{ok=false,stage}));
        return 2;
    }
}
