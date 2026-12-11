# Resolve local IIS aliases and flush cutover records before live effects.
if ($null -eq ('Clc.Deployment.NativeStorage' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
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

        [DllImport("shell32.dll", ExactSpelling=true)]
        private static extern int SHGetKnownFolderPath(in Guid id, uint flags, IntPtr token, out IntPtr path);

        public static string ProgramData() {
            var id=new Guid("62AB5D82-FDC1-4DC3-A9DD-070D1D495D97");
            Marshal.ThrowExceptionForHR(SHGetKnownFolderPath(in id,0x4000,IntPtr.Zero,out var path));
            try {
                var root=Marshal.PtrToStringUni(path) ?? throw new InvalidOperationException("ProgramData is unavailable.");
                return root.Replace("%SystemDrive%",Environment.SystemDirectory.Substring(0,2),StringComparison.OrdinalIgnoreCase);
            } finally { Marshal.FreeCoTaskMem(path); }
        }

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

        public static int GetDirectoryCreateAccessError(string path) {
            const uint addFile=0x2, addSubdirectory=0x4, openExisting=3, directoryHandle=0x02000000;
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

function Get-ClcProgramDataRoot {
    $path=[Clc.Deployment.NativeStorage]::ProgramData()
    if ($path.Contains('%')) { Stop-ClcError Clc.UnsafePath 'Could not identify the native ProgramData path.' }
    Assert-ClcStoragePath $path -Directory
    return $path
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
    if ((Test-ClcPathAncestry $root $Path) -and
        $Path.Substring($root.Length).TrimStart('\') -notmatch '^clc-[a-z0-9][a-z0-9-]{0,63}\\') {
        Stop-ClcError Clc.UnsafePath 'Use an assigned CLC application namespace for package output in ProgramData.'
    }
}

function Open-ClcReadFile {
    param([string] $Path,[IO.FileShare] $Share='Read')
    Assert-ClcStoragePath $Path
    try { return [IO.File]::Open($Path,'Open','Read',$Share) }
    catch { Stop-ClcError Clc.StorageFailed "Could not read '$Path'. Check file access and sharing." }
}
