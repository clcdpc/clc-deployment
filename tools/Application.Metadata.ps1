Set-StrictMode -Version Latest; $ErrorActionPreference='Stop'
if ($null -eq ('Clc.Release.Metadata' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Collections.Generic;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
namespace Clc.Release {
 public static class Metadata {
  public static Dictionary<string,string> Read(string path) {
   using(var file=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read)) {
    return Read(file);
   }
  }
  // Metadata only: never load or execute the inspected application assembly.
  public static Dictionary<string,string> Read(Stream file) {
    if(file.Length>268435456) throw new IOException("Metadata bound.");
    using(var pe=new PEReader(file,PEStreamOptions.LeaveOpen)) {
     var reader=pe.GetMetadataReader(); var result=new Dictionary<string,string>(StringComparer.Ordinal);
     foreach(var handle in reader.GetAssemblyDefinition().GetCustomAttributes()) {
      var attribute=reader.GetCustomAttribute(handle);
      if(attribute.Constructor.Kind!=HandleKind.MemberReference) continue;
      var constructor=reader.GetMemberReference((MemberReferenceHandle)attribute.Constructor);
      if(constructor.Parent.Kind!=HandleKind.TypeReference) continue;
      var type=reader.GetTypeReference((TypeReferenceHandle)constructor.Parent);
      if(reader.GetString(type.Namespace)!="System.Reflection" || reader.GetString(type.Name)!="AssemblyMetadataAttribute") continue;
      if(type.ResolutionScope.Kind!=HandleKind.AssemblyReference ||
         !IsFrameworkScope(reader.GetAssemblyReference((AssemblyReferenceHandle)type.ResolutionScope))) continue;
      var signature=reader.GetBlobReader(constructor.Signature);
      // Instance .ctor(string, string) returning void, with the default calling convention.
      if(!reader.StringComparer.Equals(constructor.Name,".ctor") || signature.Length!=5 ||
         signature.ReadSignatureHeader().RawValue!=0x20 || signature.ReadCompressedInteger()!=2 ||
         signature.ReadSignatureTypeCode()!=SignatureTypeCode.Void ||
         signature.ReadSignatureTypeCode()!=SignatureTypeCode.String ||
         signature.ReadSignatureTypeCode()!=SignatureTypeCode.String) throw new IOException("Invalid metadata constructor.");
      var blob=reader.GetBlobReader(attribute.Value); if(blob.ReadUInt16()!=1) throw new IOException("Invalid metadata.");
      var key=blob.ReadSerializedString(); var value=blob.ReadSerializedString();
      if(blob.ReadUInt16()!=0 || blob.RemainingBytes!=0) throw new IOException("Invalid metadata.");
      if(key!="Clc.ApplicationId" && key!="Clc.ReleaseId" && key!="Clc.SourceCommit" && key!="Clc.IdentityKind" && key!="Clc.ReleaseTag" && key!="Clc.TargetId") continue;
      if(value==null || value.Length>256 || !result.TryAdd(key,value)) throw new IOException("Invalid metadata.");
     }
     return result;
    }
  }
  // .NET implementation and framework facades that forward this type.
  private static bool IsFrameworkScope(AssemblyReference reference) {
   var assembly=reference.GetAssemblyName();
   if(!String.IsNullOrEmpty(assembly.CultureName) || assembly.ContentType!=System.Reflection.AssemblyContentType.Default) return false;
   var token=assembly.GetPublicKeyToken();
   if(token==null || token.Length!=8) return false;
   var key=Convert.ToHexString(token);
   switch(assembly.Name.ToUpperInvariant()) {
    case "SYSTEM.PRIVATE.CORELIB": return key=="7CEC85D7BEA7798E";
    case "SYSTEM.RUNTIME": return key=="B03F5F7F11D50A3A";
    case "MSCORLIB": return key=="B77A5C561934E089";
    case "NETSTANDARD": return key=="CC7B13FFCD2DDD51";
    default: return false;
   }
  }
 }
}
'@
}
function Get-ClcEmbeddedMetadata([string] $Path) { [Clc.Release.Metadata]::Read($Path) }
