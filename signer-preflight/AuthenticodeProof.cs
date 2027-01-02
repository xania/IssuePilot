using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
using System.Text;

namespace IssuePilot.SignerInstaller;

// Source-only Windows Authenticode query. No file execution, no UI, no
// online/network revocation retrieval. Missing cache or trust provider
// evidence is failure, never fallback to an unverified PE certificate.
internal static class AuthenticodeProof
{
    private static readonly Guid GenericVerifyV2=new("00aac56b-cd44-11d0-8cc2-00c04fc295ee");
    [StructLayout(LayoutKind.Sequential)]
    private struct TrustFile
    {
        internal uint Size;
        internal IntPtr Path,File,KnownSubject;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct TrustData
    {
        internal uint Size;
        internal IntPtr PolicyCallbackData,SipClientData;
        internal uint UIChoice,RevocationChecks,UnionChoice;
        internal IntPtr Info;
        internal uint StateAction;
        internal IntPtr State,Url;
        internal uint ProviderFlags,UIContext;
        internal IntPtr SignatureSettings;
    }
    // First documented fields of CRYPT_PROVIDER_CERT. We read only the
    // leaf context returned by the actual verified WinTrust provider chain.
    [StructLayout(LayoutKind.Sequential)]
    private struct ProviderCert
    {
        internal uint Size;
        internal IntPtr CertContext;
    }
    [DllImport("wintrust.dll",ExactSpelling=true)]
    private static extern int WinVerifyTrust(IntPtr window,ref Guid action,ref TrustData data);
    [DllImport("wintrust.dll",ExactSpelling=true)]
    private static extern IntPtr WTHelperProvDataFromStateData(IntPtr state);
    [DllImport("wintrust.dll",ExactSpelling=true)]
    private static extern IntPtr WTHelperGetProvSignerFromChain(IntPtr data,uint index,[MarshalAs(UnmanagedType.Bool)]bool counterSigner,uint counterIndex);
    [DllImport("wintrust.dll",ExactSpelling=true)]
    private static extern IntPtr WTHelperGetProvCertFromChain(IntPtr signer,uint index);
    [DllImport("crypt32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern uint CertGetNameStringW(IntPtr cert,uint type,uint flags,IntPtr parameter,StringBuilder? name,uint size);

    internal static void VerifyMicrosoft(SafeFileHandle file,string path)
    {
        Native.AssertPath(file,path,false);
        var pathPointer=Marshal.StringToHGlobalUni(path);
        var infoPointer=Marshal.AllocHGlobal(Marshal.SizeOf<TrustFile>());
        bool added=false;
        var action=GenericVerifyV2;
        var data=new TrustData
        {
            Size=(uint)Marshal.SizeOf<TrustData>(),UIChoice=2,RevocationChecks=1,
            UnionChoice=1,Info=infoPointer,StateAction=1,
            ProviderFlags=0x1080 // CACHE_ONLY_URL_RETRIEVAL | REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT
        };
        try
        {
            file.DangerousAddRef(ref added);
            var info=new TrustFile{Size=(uint)Marshal.SizeOf<TrustFile>(),Path=pathPointer,File=file.DangerousGetHandle()};
            Marshal.StructureToPtr(info,infoPointer,false);
            int status=WinVerifyTrust(new IntPtr(-1),ref action,ref data);
            string? publisher=null;
            if(status==0 && data.State!=IntPtr.Zero)
            {
                var provider=WTHelperProvDataFromStateData(data.State);
                var signer=provider==IntPtr.Zero?IntPtr.Zero:WTHelperGetProvSignerFromChain(provider,0,false,0);
                var leaf=signer==IntPtr.Zero?IntPtr.Zero:WTHelperGetProvCertFromChain(signer,0);
                if(leaf!=IntPtr.Zero)
                {
                    var cert=Marshal.PtrToStructure<ProviderCert>(leaf);
                    if(cert.Size>=Marshal.SizeOf<ProviderCert>() && cert.Size<=4096 && cert.CertContext!=IntPtr.Zero)
                    {
                        uint size=CertGetNameStringW(cert.CertContext,4,0,IntPtr.Zero,null,0);
                        if(size>1 && size<=512)
                        {
                            var name=new StringBuilder((int)size);
                            if(CertGetNameStringW(cert.CertContext,4,0,IntPtr.Zero,name,size)==size)
                                publisher=name.ToString();
                        }
                    }
                }
            }
            OperatorPreflightPolicy.RequirePublisher(status,publisher);
            Native.AssertPath(file,path,false);
        }
        finally
        {
            if(data.State!=IntPtr.Zero)
            {
                data.StateAction=2;
                _=WinVerifyTrust(new IntPtr(-1),ref action,ref data);
            }
            if(added)file.DangerousRelease();
            Marshal.FreeHGlobal(infoPointer);Marshal.FreeHGlobal(pathPointer);
        }
    }
}
