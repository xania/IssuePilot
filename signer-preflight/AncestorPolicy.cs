using System.Security.AccessControl;
using System.Security.Principal;

namespace IssuePilot.SignerInstaller;

// Conservative sufficient condition for trust of an EXISTING system ancestor.
// This is not a Windows AccessCheck substitute or evidence of actual MXC token
// denial: do not infer safety from a deny ACE, group enumeration or an
// unavailable descriptor. Installer activation still needs actual proof.
internal static class AncestorPolicy
{
    private static readonly HashSet<string> TrustedSids=new(StringComparer.Ordinal)
    {
        "S-1-5-18", // LOCAL SYSTEM
        "S-1-5-32-544", // Built-in Administrators
        "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464" // TrustedInstaller
    };
    // Read/list, read EA/attributes, traverse, READ_CONTROL, SYNCHRONIZE,
    // generic read and generic execute. No DELETE, DELETE_CHILD, WRITE_DAC,
    // WRITE_OWNER, write data/EA/attributes, generic write/all.
    private const uint ReadOnly=0xA01200A9;
    private const uint AddSubdirectory=0x4;
    internal static void RequireTrusted(RawSecurityDescriptor descriptor,bool allowUntrustedSubdirectoryCreate)
    {
        if(descriptor.Owner is null || !TrustedSids.Contains(descriptor.Owner.Value) ||
            (descriptor.ControlFlags&ControlFlags.DiscretionaryAclPresent)==0 ||
            descriptor.DiscretionaryAcl is null)
            throw new InvalidDataException("Existing ancestor owner or DACL is untrusted.");
        uint allowed=ReadOnly|(allowUntrustedSubdirectoryCreate?AddSubdirectory:0);
        foreach(GenericAce generic in descriptor.DiscretionaryAcl)
        {
            if(generic is not CommonAce ace || ace.IsCallback ||
                ace.AceQualifier is not (AceQualifier.AccessAllowed or AceQualifier.AccessDenied))
                throw new InvalidDataException("Unknown or conditional ancestor ACE.");
            if((ace.AceFlags&AceFlags.InheritOnly)!=0) continue;
            if(ace.AceQualifier==AceQualifier.AccessDenied || TrustedSids.Contains(ace.SecurityIdentifier.Value))
                continue;
            uint mask=unchecked((uint)ace.AccessMask);
            if((mask&~allowed)!=0)
                throw new InvalidDataException("Untrusted ancestor principal has mutation or unknown rights.");
        }
    }
}
