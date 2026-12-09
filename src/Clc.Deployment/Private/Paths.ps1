# Windows file identity interop and exact-handle publication of owned build output.
if ($null -eq ('Clc.Foundation.NativePaths' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Clc.Foundation {
    public sealed class PathFacts {
        public string CanonicalPath, VolumeId, FileId, PhysicalPath;
        public uint Attributes, LinkCount;
        public string ValidationPolicy;
    }
    public static class NativePaths {
        [DllImport("shell32.dll", CharSet=CharSet.Unicode), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern int SHGetKnownFolderPath(ref Guid id, uint flags, IntPtr token, out IntPtr path);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern uint GetSystemWindowsDirectoryW(StringBuilder path, uint size);
        public static string WindowsDirectory() {
            var windows = new StringBuilder(32768);
            uint length = GetSystemWindowsDirectoryW(windows, (uint)windows.Capacity);
            if (length == 0 || length >= windows.Capacity) throw new IOException("System directory unavailable.");
            return windows.ToString();
        }
        public static string ProgramData() {
            string drive = Path.GetPathRoot(WindowsDirectory()).TrimEnd('\\');
            string inheritedDrive = Environment.GetEnvironmentVariable("SystemDrive") ?? "";
            if (inheritedDrive.Length != 0 && !String.Equals(inheritedDrive.TrimEnd('\\'), drive, StringComparison.OrdinalIgnoreCase)) throw new IOException("System drive differs.");
            var id = new Guid("62AB5D82-FDC1-4DC3-A9DD-070D1D495D97"); IntPtr pointer;
            if (SHGetKnownFolderPath(ref id, 0x4000, IntPtr.Zero, out pointer) != 0) throw new IOException("Known folder unavailable.");
            string value; try { value = Marshal.PtrToStringUni(pointer); } finally { Marshal.FreeCoTaskMem(pointer); }
            if (value.StartsWith("%SystemDrive%\\", StringComparison.OrdinalIgnoreCase)) value = drive + value.Substring(13);
            if (String.IsNullOrEmpty(value) || value.Contains('%') || !Path.IsPathFullyQualified(value)) throw new IOException("Known folder is ambiguous.");
            return value;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct Info {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct StreamInfo {
            public long Size;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)] public string Name;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct UnicodeString {
            public ushort Length, MaximumLength;
            public IntPtr Buffer;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct ObjectAttributes {
            public int Length;
            public IntPtr RootDirectory, ObjectName;
            public uint Attributes;
            public IntPtr SecurityDescriptor, SecurityQualityOfService;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct IoStatusBlock {
            public IntPtr Status;
            public UIntPtr Information;
        }
        [DllImport("ntdll.dll"), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern int NtOpenFile(out SafeFileHandle handle, uint access, in ObjectAttributes attributes,
            out IoStatusBlock status, uint share, uint options);
        [DllImport("ntdll.dll"), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern uint RtlNtStatusToDosError(int status);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint mode, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError=true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool FlushFileBuffers(SafeFileHandle handle);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern bool CreateDirectoryW(string path, IntPtr security);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int kind, out uint info, uint size);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder path, uint size, uint flags);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern uint GetLongPathNameW(string path, StringBuilder result, uint size);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern uint QueryDosDeviceW(string name, StringBuilder target, uint size);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool GetVolumeInformationByHandleW(SafeFileHandle handle, StringBuilder name, uint nameSize, out uint serial, out uint max, out uint flags, StringBuilder fs, uint fsSize);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern IntPtr FindFirstStreamW(string path, int level, out StreamInfo info, uint flags);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool FindNextStreamW(IntPtr handle, out StreamInfo info);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool FindClose(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, IntPtr data, uint size);
        [DllImport("advapi32.dll", SetLastError=true)]
        private static extern bool GetKernelObjectSecurity(SafeFileHandle handle, uint requested, byte[] descriptor, uint length, out uint needed);
        private static IOException Failure() { return new IOException("Windows path observation failed.", new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error())); }
        // An owned GUID leaf can extend a separately validated managed parent past MAX_PATH.
        private static string NativePath(string path) => path.Length > 240 ? @"\\?\" + path : path;
        public static void CreateNewDirectory(string path) {
            if (!CreateDirectoryW(path, IntPtr.Zero)) {
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            }
        }
        public static SafeFileHandle Open(string path) {
            // Metadata observation only. Read sharing with metadata-only access
            // does NOT constitute a byte or directory-rename lease.
            var handle = CreateFileW(NativePath(path), 0x20080, 1, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
            if (handle.IsInvalid) { handle.Dispose(); throw Failure(); }
            return handle;
        }
        public static SafeFileHandle OpenPinnedDirectory(string path) {
            // LIST_DIRECTORY + READ_CONTROL + READ_ATTRIBUTES, read sharing only.
            // Keep this separate from transient observations and state-CAS handles.
            var handle = CreateFileW(path, 0x20081, 1, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
            if (handle.IsInvalid) { handle.Dispose(); throw Failure(); }
            return handle;
        }
        public static SafeFileHandle OpenPinnedMutableDirectory(string path) {
            // Mutable output parents must permit the target-directory write open
            // used by FileRenameInfo. LIST_DIRECTORY plus no delete sharing still
            // prevents renaming this held directory; child CAS remains possible.
            var handle = CreateFileW(path, 0x20081, 3, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
            if (handle.IsInvalid) { handle.Dispose(); throw Failure(); }
            return handle;
        }
        public static SafeFileHandle OpenExistingOrNull(string path) {
            // OPEN_REPARSE_POINT lets callers reject even a dangling reparse leaf.
            var handle = CreateFileW(path, 0x20080, 1, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
            if (!handle.IsInvalid) return handle;
            int error = Marshal.GetLastWin32Error();
            handle.Dispose();
            if (error == 2 || error == 3) return null; // genuine file/path absence only
            throw new IOException("Windows path observation failed.", new System.ComponentModel.Win32Exception(error));
        }

        public static FileStream OpenDeploymentLock(string path, out bool created) {
            var handle = CreateFileW(path, 0xC0000000, 0, IntPtr.Zero, 4, 0x02200000, IntPtr.Zero);
            int error = Marshal.GetLastWin32Error();
            if (handle.IsInvalid) { handle.Dispose(); throw Failure(); }
            created = error != 183; // OPEN_ALWAYS reports ERROR_ALREADY_EXISTS for an existing lock.
            try { return new FileStream(handle, FileAccess.ReadWrite); }
            catch { handle.Dispose(); throw; }
        }
        private static SafeFileHandle OpenForPublication(string path, uint access, uint share, bool directory) {
            var handle = CreateFileW(path, access, share, IntPtr.Zero, 3,
                directory ? 0x02200000u : 0x00200000u, IntPtr.Zero);
            if (handle.IsInvalid) { handle.Dispose(); throw Failure(); }
            return handle;
        }
        [DllImport("kernel32.dll", SetLastError=true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern SafeFileHandle ReOpenFile(SafeFileHandle original, uint access, uint share, uint flags);
        private static int TryReopen(SafeFileHandle handle, uint access) {
            using var probe = ReOpenFile(handle, access, 7, 0x00200000); // All shares, OPEN_REPARSE_POINT.
            if (!probe.IsInvalid) return 0;
            int error = Marshal.GetLastWin32Error();
            if (error != 5 && error != 32) throw new System.ComponentModel.Win32Exception(error);
            return error;
        }
        public static bool DetectsImageSharingConflict(SafeFileHandle handle, bool replace) {
            // NTFS checks mapped images on FILE_WRITE_DATA. Access denied cannot identify a mapping.
            if (TryReopen(handle, 2) != 32) return false;
            // A reader denying write sharing already prevents classic replacement. For removal,
            // FILE_APPEND_DATA tests the same ordinary write sharing without testing the image section.
            return replace || TryReopen(handle, 4) == 0;
        }
        public static SafeFileHandle OpenForWriteData(string path) => OpenForPublication(path, 2, 7, false);
        public static SafeFileHandle OpenForAddFile(string path) => OpenForPublication(path, 2, 7, true);
        public static SafeFileHandle OpenForDelete(string path, bool directory, bool replace) {
            // Removal is compatible with existing readers that share Delete.
            var handle = OpenForPublication(path, 0x10000, replace ? 0u : 7u, directory);
            if (!replace) return handle;
            handle.Dispose();
            // Classic replacement also conflicts with metadata-only handles, which bypass share checks.
            // NTFS FILE_RESERVE_OPFILTER rejects existing opens. The caller observes and closes it without requesting an oplock.
            string nativePath = @"\??\" + path;
            IntPtr buffer = Marshal.StringToHGlobalUni(nativePath);
            try {
                IntPtr name = Marshal.AllocHGlobal(Marshal.SizeOf<UnicodeString>());
                try {
                    ushort length = checked((ushort)(nativePath.Length * 2));
                    Marshal.StructureToPtr(new UnicodeString { Length=length, MaximumLength=checked((ushort)(length+2)), Buffer=buffer }, name, false);
                    var attributes = new ObjectAttributes { Length=Marshal.SizeOf<ObjectAttributes>(), ObjectName=name, Attributes=0x40 };
                    // FILE_READ_ATTRIBUTES, all shares, FILE_OPEN_REPARSE_POINT | FILE_RESERVE_OPFILTER | FILE_NON_DIRECTORY_FILE.
                    int status = NtOpenFile(out handle, 0x80, in attributes, out _, 7, 0x00300040);
                    if (status == 0) return handle;
                    handle.Dispose();
                    throw new System.ComponentModel.Win32Exception((int)RtlNtStatusToDosError(status));
                } finally { Marshal.FreeHGlobal(name); }
            } finally { Marshal.FreeHGlobal(buffer); }
        }
        public static void FlushVolume(string drive) {
            // GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_EXISTING.
            using (var handle = CreateFileW(@"\\.\" + drive, 0x40000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
                if (handle.IsInvalid || !FlushFileBuffers(handle)) {
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                }
            }
        }
        public static FileStream CreateOutput(string path) {
            // CREATE_NEW with DELETE access permits rename/delete of this exact held file.
            // Only the derived owned temp uses an extended DOS path: its GUID leaf may
            // exceed MAX_PATH while the separately validated final destination stays <=240.
            var handle = CreateFileW(@"\\?\" + path, 0xC0010000, 0, IntPtr.Zero, 1, 0x80, IntPtr.Zero);
            if (handle.IsInvalid) { handle.Dispose(); throw Failure(); }
            try { return new FileStream(handle, FileAccess.ReadWrite); }
            catch { DeleteOutput(handle); handle.Dispose(); throw; }
        }
        public static byte[] SecurityDescriptor(SafeFileHandle handle) {
            uint needed;
            GetKernelObjectSecurity(handle,7,null,0,out needed);
            if (needed==0 || needed>65536) throw Failure();
            var data=new byte[needed];
            if (!GetKernelObjectSecurity(handle,7,data,needed,out needed)) throw Failure();
            return data;
        }
        public static string SecurityHash(SafeFileHandle handle) =>
            Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(SecurityDescriptor(handle))).ToLowerInvariant();
        [DllImport("advapi32.dll", SetLastError=true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern bool SetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor);
        public static void PublishFile(string path, string destination, byte[] descriptor, bool replace) {
            // Keep DELETE and WRITE_DAC on the handle even if the destination DACL prevents reopening.
            using var handle = OpenForPublication(path, 0x50000, 0, false);
            if (!SetKernelObjectSecurity(handle, 4, descriptor)) throw Failure();
            PublishOutput(handle, destination, replace);
        }
        public static void PublishOutput(SafeFileHandle handle, string destination, bool replace = false) {
            byte[] name = Encoding.Unicode.GetBytes(destination);
            int rootOffset = IntPtr.Size == 8 ? 8 : 4;
            int lengthOffset = rootOffset + IntPtr.Size;
            int nameOffset = lengthOffset + 4;
            int size = nameOffset + name.Length + 2;
            IntPtr data = Marshal.AllocHGlobal(size);
            try {
                for (int i = 0; i < size; i++) Marshal.WriteByte(data,i,0);
                Marshal.WriteByte(data, replace ? (byte)1 : (byte)0);
                Marshal.WriteIntPtr(data,rootOffset,IntPtr.Zero);
                Marshal.WriteInt32(data,lengthOffset,name.Length);
                Marshal.Copy(name,0,IntPtr.Add(data,nameOffset),name.Length);
                // FileRenameInfo uses classic same-volume rename semantics.
                if (!SetFileInformationByHandle(handle,3,data,(uint)size)) throw Failure();
            } finally { Marshal.FreeHGlobal(data); }
        }
        public static void DeleteOutput(SafeFileHandle handle) {
            IntPtr data = Marshal.AllocHGlobal(1);
            try {
                Marshal.WriteByte(data,1);
                if (!SetFileInformationByHandle(handle,4,data,1)) throw Failure();
            } finally { Marshal.FreeHGlobal(data); }
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true), DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        private static extern bool GetDiskFreeSpaceW(string root, out uint sectorsPerCluster, out uint bytesPerSector, out uint freeClusters, out uint totalClusters);
        public static long AllocationUnitSize(string root) {
            if (!GetDiskFreeSpaceW(root, out uint sectors, out uint bytes, out _, out _)) throw Failure();
            if (sectors == 0 || bytes == 0) throw new IOException("Volume allocation unit is unavailable.");
            return checked((long)sectors * bytes);
        }
        public static string DriveTarget(string drive) {
            var value = new StringBuilder(1024);
            if (QueryDosDeviceW(drive, value, 1024) == 0) throw Failure();
            return value.ToString();
        }
        public static string LongPath(string path) {
            var value = new StringBuilder(1024);
            uint size = GetLongPathNameW(NativePath(path), value, 1024);
            if (size == 0 || size >= 1024) throw Failure();
            return path.Length > 240 ? value.ToString(4, (int)size-4) : value.ToString();
        }
        public static uint DirectoryCaseFlags(SafeFileHandle handle) {
            uint flags;
            // FileCaseSensitiveInfo on the exact directory handle, Windows 2022+.
            if (!GetFileInformationByHandleEx(handle,23,out flags,4)) throw Failure();
            return flags;
        }
        private static string FinalPath(SafeFileHandle handle, uint flags) {
            var value = new StringBuilder(1024);
            uint size = GetFinalPathNameByHandleW(handle, value, 1024, flags);
            if (size == 0 || size >= 1024) throw Failure();
            return value.ToString();
        }
        public static PathFacts Observe(SafeFileHandle handle) {
            Info info;
            if (!GetFileInformationByHandle(handle, out info)) throw Failure();
            var fs = new StringBuilder(32);
            uint serial, max, flags;
            if (!GetVolumeInformationByHandleW(handle, null, 0, out serial, out max, out flags, fs, 32)) throw Failure();
            if (fs.ToString() != "NTFS") throw new NotSupportedException();
            string dos = FinalPath(handle, 0);
            string volume = FinalPath(handle, 1);
            if (!dos.StartsWith(@"\\?\") || !volume.StartsWith(@"\\?\Volume{")) throw new NotSupportedException();
            int end = volume.IndexOf('}');
            return new PathFacts { CanonicalPath=dos.Substring(4), VolumeId=volume.Substring(0,end+2).ToLowerInvariant(),
                PhysicalPath=volume.Substring(0,end+2).ToLowerInvariant()+volume.Substring(end+2),
                FileId=(((ulong)info.IndexHigh << 32) | info.IndexLow).ToString("x16"), Attributes=info.Attributes, LinkCount=info.Links };
        }
        public static bool HasNamedStreams(string path) {
            StreamInfo info;
            IntPtr handle = FindFirstStreamW(NativePath(path), 0, out info, 0);
            if (handle == new IntPtr(-1)) {
                if (Marshal.GetLastWin32Error() == 38) return false; // empty stream enumeration
                throw Failure();
            }
            try {
                do { if (info.Name != "::$DATA") return true; } while (FindNextStreamW(handle, out info));
                if (Marshal.GetLastWin32Error() != 38) throw Failure();
                return false;
            } finally { FindClose(handle); }
        }
    }
}
'@
}

function Assert-ClcPathComponent {
    param($Name, [string] $Code = 'Clc.UnsafePath', [switch] $Ascii, [switch] $AllowTemporary)
    if ($Name -isnot [string] -or -not $Name -or $Name -in @('.','..') -or $Name -match '[\x00-\x1f\x7f\\/:*?"<>|]' -or $Name -match '[. ]$' -or
        ($Ascii -and $Name -cnotmatch '^[A-Za-z0-9_.-]+$') -or
        (-not $AllowTemporary -and $Name.StartsWith('.clc-', [StringComparison]::OrdinalIgnoreCase)) -or
        $Name -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])($|\.)') { Stop-ClcError $Code 'Invalid path component spelling.' }
}

function Assert-ClcArchiveName {
    param($Name, [switch] $PayloadOnly, [switch] $Directory, [switch] $AllowTemporary)
    if ($Name -isnot [string] -or $Name.Length -gt 240 -or $Name.Length -eq 0) { Stop-ClcError Clc.UnsafeArchive }
    if ($Directory) {
        if (-not $Name.EndsWith('/')) { Stop-ClcError Clc.UnsafeArchive }
        $Name = $Name.Substring(0, $Name.Length - 1)
    }
    foreach ($part in $Name.Split('/')) { Assert-ClcPathComponent $part Clc.UnsafeArchive -Ascii -AllowTemporary:$AllowTemporary }
    if ($PayloadOnly -and (-not $Name.StartsWith('application/', [StringComparison]::Ordinal) -or $Name.Length -eq 12)) { Stop-ClcError Clc.UnsafeArchive }
}

function Get-ClcNamePrefixes {
    param([string] $Name)
    $index = $Name.IndexOf('/')
    while ($index -ge 0) {
        $Name.Substring(0, $index)
        $index = $Name.IndexOf('/', $index + 1)
    }
}

function Test-ClcPathAncestry {
    param([string] $Ancestor, [string] $Child)
    return $Child.Equals($Ancestor, [StringComparison]::OrdinalIgnoreCase) -or
        $Child.StartsWith($Ancestor.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Assert-ClcPathSpelling {
    param([string] $Path, [switch] $Temporary)
    if (-not $IsWindows) { Stop-ClcError Clc.UnsafePath 'Use native local Windows NTFS storage.' }
    $ownedLeaf=$Temporary -and $Path -cmatch '\\\.clc-[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\.tmp\z'
    $boundedLength=if ($ownedLeaf) { $Path.LastIndexOf('\') } else { $Path.Length }
    if ($boundedLength -gt 240 -or $Path -cnotmatch '^[A-Za-z]:\\' -or $Path.Substring(2).Contains(':')) {
        Stop-ClcError Clc.UnsafePath 'Use a full local drive path of at most 240 characters without a stream name.'
    }
    if ($Path.Length -gt 3) {
        $components=$Path.Substring(3).Split('\')
        for ($i=0;$i -lt $components.Count;$i++) {
            Assert-ClcPathComponent $components[$i] -AllowTemporary:($ownedLeaf -and $i -eq $components.Count-1)
        }
    }
    $driveTarget = [Clc.Foundation.NativePaths]::DriveTarget($Path.Substring(0,2))
    if ($driveTarget -cnotmatch '^\\Device\\HarddiskVolume[0-9]+$') {
        Stop-ClcError Clc.UnsafePath 'The drive must map directly to a local NTFS volume.'
    }
}

function Assert-ClcProtectedPath {
    param([string] $Path, $Facts = $null, [string] $ProgramData = (Get-ClcProgramDataRoot))
    if ($Path.Length -le 3) { Stop-ClcError Clc.UnsafePath }
    $windows = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
    $protected = @($windows, [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles),
        [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFilesX86))
    foreach ($root in $protected) {
        if (-not $root) { continue }
        if (Test-ClcPathAncestry $root $Path) { Stop-ClcError Clc.UnsafePath }
        if ($null -ne $Facts) {
            $handle = [Clc.Foundation.NativePaths]::Open($root)
            try {
                $protectedFacts = [Clc.Foundation.NativePaths]::Observe($handle)
                if (Test-ClcPathAncestry $protectedFacts.PhysicalPath $Facts.PhysicalPath) { Stop-ClcError Clc.UnsafePath }
            } finally { $handle.Dispose() }
        }
    }
    # Infrastructure may provision dedicated CLC namespaces in ProgramData for
    # host-local application resources. Never admit ProgramData itself or
    # another product's namespace. The ordinary physical/ACL/disjoint checks are
    # still mandatory; this is a path admission rule, never authorization.
    if ($programData -and (Test-ClcPathAncestry $programData $Path)) {
        $relative=$Path.Substring($programData.Length).TrimStart('\')
        if ($relative -cnotmatch '^clc-[a-z0-9][a-z0-9-]{0,63}(\\|$)') { Stop-ClcError Clc.UnsafePath }
    }
    if ($programData -and $null -ne $Facts) {
        $handle=[Clc.Foundation.NativePaths]::Open($programData)
        try {
            $programDataFacts=[Clc.Foundation.NativePaths]::Observe($handle)
            if (Test-ClcPathAncestry $programDataFacts.PhysicalPath $Facts.PhysicalPath) {
                $relative=$Facts.PhysicalPath.Substring($programDataFacts.PhysicalPath.Length).TrimStart('\')
                if ($relative -cnotmatch '^clc-[a-z0-9][a-z0-9-]{0,63}(\\|$)') { Stop-ClcError Clc.UnsafePath }
            }
        } finally { $handle.Dispose() }
    }
    if ($Path.Substring(3) -imatch '^(\$Recycle\.Bin|System Volume Information|Recovery|Boot)(\\|$)') { Stop-ClcError Clc.UnsafePath }
}

function Get-ClcProgramDataRoot {
    try { $path=[Clc.Foundation.NativePaths]::ProgramData() }
    catch { Stop-ClcError Clc.UnsafePath 'Could not resolve native ProgramData. Check the Windows known folder and SystemDrive environment setting.' }
    try { Assert-ClcPathSpelling $path }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') { Stop-ClcError Clc.UnsafePath "Native ProgramData. $($_.Exception.Message)" }
        Stop-ClcError Clc.UnsafePath 'Could not validate the native ProgramData path. Check its local drive mapping.'
    }
    if ($env:ProgramData -and -not $env:ProgramData.Equals($path,[StringComparison]::OrdinalIgnoreCase)) {
        Stop-ClcError Clc.UnsafePath 'The ProgramData environment setting differs from the native Windows known folder.'
    }
    return $path
}

function Get-ClcDirectoryCaseFlags {
    param([Microsoft.Win32.SafeHandles.SafeFileHandle] $Handle)
    try { return [Clc.Foundation.NativePaths]::DirectoryCaseFlags($Handle) }
    catch { Stop-ClcError Clc.UnsafePath 'Could not inspect native directory case sensitivity.' }
}

function Assert-ClcExistingEntrySharing {
    param([string] $Path,$Facts,[ValidateSet('Remove','Replace','PublishFiles')][string] $Operation)
    $directory=[bool]($Facts.Attributes -band [IO.FileAttributes]::Directory)
    try {
        $handle=if ($Operation -eq 'PublishFiles') { [Clc.Foundation.NativePaths]::OpenForAddFile($Path) }
            else { [Clc.Foundation.NativePaths]::OpenForDelete($Path,$directory,($Operation -eq 'Replace')) }
        try {
            $opened=[Clc.Foundation.NativePaths]::Observe($handle)
            $imageConflict=-not $directory -and [Clc.Foundation.NativePaths]::DetectsImageSharingConflict($handle,($Operation -eq 'Replace'))
        }
        finally { $handle.Dispose() }
    } catch {
        $detail=if ($Operation -eq 'PublishFiles') {
            "publish files in '$Path'. Close conflicting handles and check Add File on the directory."
        } else {
            "$($Operation.ToLowerInvariant()) '$Path'. Close conflicting handles and check Delete on the entry or Delete Child on its parent."
        }
        Stop-ClcError Clc.InsufficientAccess "Could not verify that deployment account '$(Get-ClcCallerSid)' can $detail"
    }
    if ($opened.VolumeId -cne $Facts.VolumeId -or $opened.FileId -cne $Facts.FileId -or
        $opened.CanonicalPath -ine $Path -or $opened.PhysicalPath -ine $Facts.PhysicalPath -or
        ($opened.Attributes -band 0x400) -ne 0 -or (($opened.Attributes -band 0x10) -ne 0) -ne $directory -or
        (-not $directory -and $opened.LinkCount -ne 1)) {
        Stop-ClcError Clc.UnsafePath "The identity of '$Path' changed during publication preflight."
    }
    if ($imageConflict) {
        Stop-ClcError Clc.InsufficientAccess "Could not $($Operation.ToLowerInvariant()) '$Path'. Close conflicting handles and release mapped executable images before retrying."
    }
}

function Assert-ClcNoNamedStreams {
    param([string] $Path)
    try { $hasNamedStreams = [Clc.Foundation.NativePaths]::HasNamedStreams($Path) }
    catch { Stop-ClcError Clc.UnsafePath 'Could not inspect native NTFS data streams.' }
    if ($hasNamedStreams) { Stop-ClcError Clc.UnsafePath 'Named NTFS alternate data streams are not allowed.' }
}

function Get-ClcPathObservation {
    param([string] $Path, [Collections.Generic.List[IDisposable]] $Handles, [switch] $Directory,
        [ValidateSet('ManagedStorage','TrustedSystemDependency','ExternalReference')][string] $Policy = 'ManagedStorage',
        [switch] $Temporary, [switch] $PinnedDirectory)
    $managed = $Policy -eq 'ManagedStorage'
    if (($PinnedDirectory -and (-not $Directory -or -not $managed)) -or ($Temporary -and ($Directory -or -not $managed)) -or
        ($Policy -eq 'ExternalReference' -and -not $Directory)) {
        Stop-ClcError Clc.UnsafePath 'Conflicting options for native path observation.'
    }
    Assert-ClcPathSpelling $Path -Temporary:$Temporary
    $externalAncestor = [IO.Path]::GetPathRoot($Path)
    if ($managed) {
        $programData = Get-ClcProgramDataRoot
        Assert-ClcProtectedPath $Path -ProgramData $programData
        # Only the OS-resolved ProgramData container and its ancestors are external
        # to admitted ProgramData storage. All named components elsewhere stay strict.
        if (Test-ClcPathAncestry $programData $Path) { $externalAncestor = $programData }
    }
    $parts = @($Path.Substring(0,3))
    if ($Path.Length -gt 3) {
        $prefix = $Path.Substring(0,2)
        foreach ($part in $Path.Substring(3).Split('\')) { $prefix += '\' + $part; $parts += $prefix }
    }
    $facts = $null
    foreach ($part in $parts) {
        # Let the caller classify native I/O failures.
        $handle = if ($PinnedDirectory -and $part -ceq $Path) { [Clc.Foundation.NativePaths]::OpenPinnedDirectory($part) }
            else { [Clc.Foundation.NativePaths]::Open($part) }
        $Handles.Add($handle)
        $facts = [Clc.Foundation.NativePaths]::Observe($handle)
        if (($facts.Attributes -band 0x400) -ne 0) { Stop-ClcError Clc.UnsafePath 'Reparse points are not allowed in the path.' }
        $longPath = [Clc.Foundation.NativePaths]::LongPath($part)
        if (-not $facts.CanonicalPath.Equals($part,[StringComparison]::OrdinalIgnoreCase) -or
            -not $longPath.Equals($part,[StringComparison]::OrdinalIgnoreCase)) {
            Stop-ClcError Clc.UnsafePath 'The path does not match its canonical native name.'
        }
        if (($facts.Attributes -band 0x10) -ne 0) {
            if ((Get-ClcDirectoryCaseFlags $handle) -ne 0) { Stop-ClcError Clc.UnsafePath 'Case-sensitive directories are not allowed.' }
        } else {
            if ($part -ne $Path -or $Directory) { Stop-ClcError Clc.UnsafePath 'Expected a directory at this path component.' }
            if ($facts.LinkCount -eq 0) { Stop-ClcError Clc.UnsafePath 'The native file has no active hard link.' }
            if ($managed -and $facts.LinkCount -ne 1) { Stop-ClcError Clc.UnsafePath 'A managed file must have exactly one hard link.' }
        }
        if ($managed -and -not (Test-ClcPathAncestry $part $externalAncestor)) { Assert-ClcNoNamedStreams $part }
    }
    if (-not $Directory -and ($facts.Attributes -band 0x10) -ne 0) {
        Stop-ClcError Clc.UnsafePath 'Expected a regular file at the path.'
    }
    if ($managed) { Assert-ClcProtectedPath $Path $facts -ProgramData $programData }
    $facts.ValidationPolicy = $Policy
    return $facts
}

function Assert-ClcDisjoint {
    param($First, $Second)
    if (($First.VolumeId -ceq $Second.VolumeId -and $First.FileId -ceq $Second.FileId) -or
        (Test-ClcPathAncestry $First.PhysicalPath $Second.PhysicalPath) -or
        (Test-ClcPathAncestry $Second.PhysicalPath $First.PhysicalPath)) { Stop-ClcError Clc.UnsafePath }
}

# For a bounded descendant walk whose complete directory ancestry is already
# held by this invocation. Observe the child itself without reopening every
# ancestor/protected root for every sibling. No caller-selected root is trusted.
function Get-ClcChildPathObservation {
    param([string] $Path, $Parent, [Collections.Generic.List[IDisposable]] $Handles, [switch] $Directory, [switch] $Temporary, [switch] $PinnedDirectory)
    try {
    if ($Parent.ValidationPolicy -ne 'ManagedStorage') { Stop-ClcError Clc.UnsafePath 'Managed descendants require a managed parent observation.' }
    Assert-ClcPathSpelling $Path -Temporary:$Temporary
    if (-not [IO.Path]::GetDirectoryName($Path).Equals($Parent.CanonicalPath,[StringComparison]::OrdinalIgnoreCase)) { Stop-ClcError Clc.UnsafePath }
    if ($PinnedDirectory -and -not $Directory) { Stop-ClcError Clc.UnsafePath }
    $handle=if ($PinnedDirectory) { [Clc.Foundation.NativePaths]::OpenPinnedDirectory($Path) }
        else { [Clc.Foundation.NativePaths]::Open($Path) }
    $Handles.Add($handle)
    $facts=[Clc.Foundation.NativePaths]::Observe($handle)
    $physical=Join-Path $Parent.PhysicalPath ([IO.Path]::GetFileName($Path))
    if (($facts.Attributes -band 0x400) -ne 0 -or $facts.VolumeId -cne $Parent.VolumeId -or
        -not $facts.CanonicalPath.Equals($Path,[StringComparison]::OrdinalIgnoreCase) -or
        -not $facts.PhysicalPath.Equals($physical,[StringComparison]::OrdinalIgnoreCase) -or
        -not [Clc.Foundation.NativePaths]::LongPath($Path).Equals($Path,[StringComparison]::OrdinalIgnoreCase) -or
        ((($facts.Attributes -band 0x10) -ne 0) -ne [bool]$Directory)) { Stop-ClcError Clc.UnsafePath }
    if ($Directory) { if ((Get-ClcDirectoryCaseFlags $handle) -ne 0) { Stop-ClcError Clc.UnsafePath } }
    elseif ($facts.LinkCount -ne 1) { Stop-ClcError Clc.UnsafePath 'A managed file must have exactly one hard link.' }
    Assert-ClcNoNamedStreams $Path
    $facts.ValidationPolicy = 'ManagedStorage'
    return $facts
    } catch {
        if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') { throw }
        Stop-ClcError Clc.UnsafePath 'Could not open or inspect the native child path.'
    }
}

function Open-ClcReadFile {
    param([string] $Path, $Facts, [Collections.Generic.List[IDisposable]] $Handles,
        [ValidateSet('ManagedStorage','TrustedSystemDependency')][string] $Policy = 'ManagedStorage')
    if ($Facts.ValidationPolicy -ne $Policy -or -not $Path.Equals($Facts.CanonicalPath,[StringComparison]::OrdinalIgnoreCase)) {
        Stop-ClcError Clc.UnsafePath 'The read requires a matching native path and validation policy.'
    }
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $Handles.Add($stream)
    Assert-ClcOpenedFileIdentity $stream.SafeFileHandle $Facts $Policy
    return $stream
}

function Assert-ClcOpenedFileIdentity {
    param([Microsoft.Win32.SafeHandles.SafeFileHandle] $Handle,$Facts,[string] $Policy)
    $opened = [Clc.Foundation.NativePaths]::Observe($Handle)
    if (($opened.Attributes -band 0x410) -ne 0) { Stop-ClcError Clc.UnsafePath 'The opened path must be a regular file without a reparse point.' }
    if ($opened.VolumeId -cne $Facts.VolumeId -or $opened.FileId -cne $Facts.FileId -or
        -not $opened.PhysicalPath.Equals($Facts.PhysicalPath,[StringComparison]::OrdinalIgnoreCase)) {
        Stop-ClcError Clc.UnsafePath 'The file identity changed between observation and opening.'
    }
    if ($opened.LinkCount -eq 0) { Stop-ClcError Clc.UnsafePath 'The opened file has no active hard link.' }
    if ($Policy -eq 'ManagedStorage' -and $opened.LinkCount -ne 1) { Stop-ClcError Clc.UnsafePath 'A managed file must have exactly one hard link.' }
}
