# Resolve local IIS aliases and flush cutover records before live effects.
if ($null -eq ('Clc.Deployment.NativeStorage' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Clc.Deployment {
    public static class NativeStorage {
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security,
            uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern uint GetFinalPathNameByHandle(SafeFileHandle file, StringBuilder path, uint length, uint flags);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool FlushFileBuffers(SafeFileHandle file);

        [StructLayout(LayoutKind.Sequential)]
        private struct FileStandardInfo {
            private long allocationSize, endOfFile;
            public uint NumberOfLinks;
            private byte deletePending, directory;
        }

        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int infoClass, out FileStandardInfo info, uint size);

        public static string PhysicalPath(string path) {
            using var handle=CreateFile(path,0,7,IntPtr.Zero,3,0x02000000,IntPtr.Zero);
            if (handle.IsInvalid) throw new Win32Exception();
            var result=new StringBuilder(32768);
            // GUID volume names unify drive letters, junctions and mount points.
            uint length=GetFinalPathNameByHandle(handle,result,(uint)result.Capacity,1);
            if (length==0 || length>=result.Capacity) throw new Win32Exception();
            return result.ToString();
        }

        public static bool HasSingleLink(SafeFileHandle file) {
            const int fileStandardInfo = 1;
            if (!GetFileInformationByHandleEx(file,fileStandardInfo,out var info,(uint)Marshal.SizeOf<FileStandardInfo>()))
                throw new Win32Exception();
            return info.NumberOfLinks==1;
        }

        // DirectorySecurity can merge and reorder existing ACEs. Keep the raw DACL and
        // use handle security so Windows doesn't reapply inheritance to descendants.
        [DllImport("advapi32.dll", SetLastError=true)]
        private static extern bool GetKernelObjectSecurity(SafeFileHandle handle, uint information,
            byte[] descriptor, uint length, out uint needed);
        [DllImport("advapi32.dll", SetLastError=true)]
        private static extern bool SetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor);

        private const uint directoryHandle=0x02000000, openExisting=3, dacl=4;

        public static RawSecurityDescriptor ReadDirectoryDacl(string path) {
            const uint readControl=0x20000;
            using var reader=CreateFile(path,readControl,7,IntPtr.Zero,openExisting,directoryHandle,IntPtr.Zero);
            if (reader.IsInvalid) { throw new Win32Exception(); }
            GetKernelObjectSecurity(reader,dacl,null,0,out uint length);
            var bytes=new byte[length];
            if (length==0 || !GetKernelObjectSecurity(reader,dacl,bytes,length,out _)) {
                throw new Win32Exception();
            }
            return new RawSecurityDescriptor(bytes,0);
        }

        public static void AddDirectoryAccess(string path, SecurityIdentifier sid, int rights) {
            const uint writeDac=0x40000;
            var descriptor=ReadDirectoryDacl(path);
            var acl=descriptor.DiscretionaryAcl;
            if (acl==null) { return; }
            int insert=acl.Count;
            for (int i=0; i<acl.Count; i++) {
                if (acl[i].IsInherited && insert==acl.Count) { insert=i; }
                if (acl[i] is not QualifiedAce ace || (ace.AceFlags & AceFlags.InheritOnly)!=0) { continue; }
                // Don't repeat grants or counter a deny. An explicit allow could override
                // an inherited deny, and we don't infer the worker's group memberships.
                if ((ace.AceType==AceType.AccessAllowed && ace.SecurityIdentifier==sid) ||
                    (ace.AceQualifier==AceQualifier.AccessDenied && (ace.IsInherited || ace.SecurityIdentifier==sid))) {
                    rights &= ~ace.AccessMask;
                }
            }
            if (rights==0) { return; }
            acl.InsertAce(insert,new CommonAce(AceFlags.None,AceQualifier.AccessAllowed,rights,sid,false,null));
            // Windows retains AUTO_INHERITED on a DACL write only with AUTO_INHERIT_REQ.
            if ((descriptor.ControlFlags & ControlFlags.DiscretionaryAclAutoInherited)!=0) {
                descriptor.SetFlags(descriptor.ControlFlags | ControlFlags.DiscretionaryAclAutoInheritRequired);
            }
            var bytes=new byte[descriptor.BinaryLength];
            descriptor.GetBinaryForm(bytes,0);
            using var writer=CreateFile(path,writeDac,7,IntPtr.Zero,openExisting,directoryHandle,IntPtr.Zero);
            if (writer.IsInvalid || !SetKernelObjectSecurity(writer,dacl,bytes)) {
                throw new Win32Exception();
            }
        }

        public static int GetDirectoryCreateAccessError(string path) {
            const uint addFile=0x2, addSubdirectory=0x4;
            using var handle=CreateFile(path,addFile|addSubdirectory,7,IntPtr.Zero,openExisting,directoryHandle,IntPtr.Zero);
            return handle.IsInvalid ? Marshal.GetLastWin32Error() : 0;
        }

        public static void FlushVolume(string drive) {
            using var handle=CreateFile(@"\\.\"+drive,0x40000000,7,IntPtr.Zero,3,0,IntPtr.Zero);
            if (handle.IsInvalid || !FlushFileBuffers(handle)) throw new Win32Exception();
        }
    }
}
'@
}

function Assert-ClcPathComponent {
    param($Name,[string] $Code='Clc.UnsafePath')
    if ($Name -isnot [string] -or -not $Name -or $Name -match '[\x00-\x1f\x7f\\/:*?"<>|]|[. ]$' -or
        $Name -match '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9¹²³]|LPT[1-9¹²³])($|[. ])') {
        Stop-ClcError $Code 'A file name uses a reserved or ambiguous Windows path component.'
    }
}

function Assert-ClcArchiveName {
    param($Name,[switch] $PayloadOnly,[switch] $Directory)
    if ($Name -isnot [string] -or -not $Name) { Stop-ClcError Clc.UnsafeArchive }
    if ($Directory) { $Name=$Name.TrimEnd('/') }
    foreach ($part in $Name.Split('/')) { Assert-ClcPathComponent $part Clc.UnsafeArchive }
    if ($PayloadOnly -and (-not $Name.StartsWith('application/',[StringComparison]::Ordinal) -or $Name.Length -eq 12)) {
        Stop-ClcError Clc.UnsafeArchive 'Archive payload must be under application/.'
    }
}

function Get-ClcNamePrefixes {
    param([string] $Name)
    for ($index=$Name.IndexOf('/'); $index -ge 0; $index=$Name.IndexOf('/',$index+1)) {
        $Name.Substring(0,$index)
    }
}

function Test-ClcPathAncestry {
    param([string] $Ancestor,[string] $Child)
    return $Child.Equals($Ancestor,[StringComparison]::OrdinalIgnoreCase) -or
        $Child.StartsWith($Ancestor.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)
}

function Assert-ClcPathSpelling {
    param([string] $Path)
    if ($Path -cnotmatch '^[A-Za-z]:\\' -or $Path.Substring(2).Contains(':')) {
        Stop-ClcError Clc.UnsafePath 'Use an absolute local drive path without a stream name.'
    }
    if ($Path.Length -gt 3) {
        foreach ($part in $Path.Substring(3).Split('\')) { Assert-ClcPathComponent $part }
    }
}

function Get-ClcPathAttributes {
    param([string] $Path)
    try { return [IO.File]::GetAttributes($Path) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $null }
}

function Assert-ClcStoragePath {
    param([string] $Path,[switch] $Directory,[switch] $AllowMissing)
    Assert-ClcPathSpelling $Path
    $current=[IO.Path]::GetPathRoot($Path)
    $drive=[IO.DriveInfo]::new($current)
    if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -cne 'NTFS') {
        Stop-ClcError Clc.UnsafePath "Use local NTFS storage for '$Path'."
    }
    $parts=@($Path.Substring($current.Length).Split('\',[StringSplitOptions]::RemoveEmptyEntries))
    for ($i=0; $i -lt $parts.Count; $i++) {
        $current=[IO.Path]::Combine($current,$parts[$i])
        $attributes=Get-ClcPathAttributes $current
        $expectDirectory=$Directory -or $i -lt $parts.Count-1
        if ($null -eq $attributes) {
            if ($AllowMissing -and $i -eq $parts.Count-1) { return }
            Stop-ClcError Clc.UnsafePath "Required path '$current' is missing."
        }
        if ($attributes -band [IO.FileAttributes]::ReparsePoint -or
            [bool]($attributes -band [IO.FileAttributes]::Directory) -ne $expectDirectory) {
            Stop-ClcError Clc.UnsafePath "Expected a regular $(@('file','directory')[[int]$expectDirectory]) at '$current'. Check for a junction, symbolic link or other redirected path."
        }
    }
}

function Test-ClcStorageEntry {
    param([string] $Path)
    return $null -ne (Get-ClcPathAttributes $Path)
}

function Get-ClcProgramDataSetting {
    # The shell known-folder API can expand an inherited SystemDrive before returning the path.
    $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList')
    try { return ,$key.GetValue('ProgramData',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
    finally { if ($key) { $key.Dispose() } }
}

function Get-ClcProgramDataRoot {
    try {
        $setting=Get-ClcProgramDataSetting
        if ($setting -isnot [string]) { throw 'Missing ProgramData setting.' }
        $drive=[IO.Path]::GetPathRoot([Environment]::SystemDirectory).TrimEnd('\')
        $path=$setting.Replace('%SystemDrive%',$drive,[StringComparison]::OrdinalIgnoreCase)
        if ($path.Contains('%')) { throw 'Unresolved ProgramData setting.' }
        Assert-ClcStoragePath $path -Directory
        return $path
    } catch [Management.Automation.PipelineStoppedException] { throw }
    catch {
        Stop-ClcError Clc.UnsafePath 'Could not verify machine ProgramData. Check the Windows ProfileList ProgramData setting and access to its local NTFS directory without redirects.'
    }
}

function Assert-ClcProtectedPath {
    param([string] $Path)
    foreach ($folder in @('Windows','ProgramFiles','ProgramFilesX86')) {
        $root=[Environment]::GetFolderPath([Environment+SpecialFolder]$folder)
        if ($root -and (Test-ClcPathAncestry $root $Path)) {
            Stop-ClcError Clc.UnsafePath "Package output cannot use the system directory '$root'."
        }
    }
    $root=Get-ClcProgramDataRoot
    if (-not (Test-ClcPathAncestry $root $Path)) { return }
    $parts=$Path.Substring($root.Length).TrimStart('\').Split('\',3)
    if ($parts.Count -ne 3 -or $parts[0] -cne $script:ClcStorageParent -or $parts[1] -cnotmatch '^[a-z0-9][a-z0-9-]{0,63}$') {
        Stop-ClcError Clc.UnsafePath 'Use an assigned CLC application namespace for package output in ProgramData.'
    }
    Assert-ClcStandardNamespace (Get-ClcHostLayout $parts[1])
}

function Open-ClcReadFile {
    param([string] $Path,[IO.FileShare] $Share='Read')
    Assert-ClcStoragePath $Path
    try { return [IO.File]::Open($Path,'Open','Read',$Share) }
    catch { Stop-ClcError Clc.StorageFailed "Could not read '$Path'. Check file access and sharing." }
}
