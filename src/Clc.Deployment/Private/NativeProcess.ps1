# Native boundaries contain no application launch or IIS mutation operation.
if ($null -eq ('Clc.Host.Native' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;
namespace Clc.Host {
    public sealed class ProcessFacts {
        public uint ProcessId;
        public long CreationFileTime;
        public bool Exited;
        public uint ExitCode;
    }
    public static class Native {
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetProcessTimes(SafeProcessHandle h, out long created, out long exited, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern uint WaitForSingleObject(SafeProcessHandle h, uint milliseconds);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetExitCodeProcess(SafeProcessHandle h, out uint code);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool TerminateProcess(SafeProcessHandle h, uint code);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint mode, uint flags, IntPtr template);
        [DllImport("advapi32.dll", SetLastError=true)]
        private static extern bool SetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor);
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
        private static extern bool LookupAccountNameW(string system, string account, [Out] byte[] sid, ref uint sidLength,
            System.Text.StringBuilder domain, ref uint domainLength, out int use);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int informationClass, byte[] buffer, uint size);
        [StructLayout(LayoutKind.Sequential)]
        private struct FileRenameInfo {
            public uint ReplaceIfExists;
            public IntPtr RootDirectory;
            public uint FileNameLength;
            public ushort FileName;
        }

        public static void PublishFile(string path, string destination, byte[] descriptor, bool replace) {
            // Keep the rename handle open while applying the destination DACL. A destination with
            // delete-child access need not grant delete on the file while it is still under Deployment.
            using var handle=CreateFileW(path,0x50000,0,IntPtr.Zero,3,0x00200000,IntPtr.Zero);
            if (handle.IsInvalid || !SetKernelObjectSecurity(handle,4,descriptor))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            var name=System.Text.Encoding.Unicode.GetBytes(destination);
            int nameOffset=(int)Marshal.OffsetOf<FileRenameInfo>(nameof(FileRenameInfo.FileName));
            int lengthOffset=(int)Marshal.OffsetOf<FileRenameInfo>(nameof(FileRenameInfo.FileNameLength));
            var rename=new byte[Math.Max(Marshal.SizeOf<FileRenameInfo>(),nameOffset+name.Length)];
            BitConverter.GetBytes(replace ? 1u : 0u).CopyTo(rename,0);
            BitConverter.GetBytes((uint)name.Length).CopyTo(rename,lengthOffset);
            name.CopyTo(rename,nameOffset);
            if (!SetFileInformationByHandle(handle,3,rename,(uint)rename.Length)) // FileRenameInfo
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        private static Exception Failure() { return new IOException("Required Windows observation failed."); }
        public static string ResolveUserSid(string account) {
            if (String.IsNullOrWhiteSpace(account) || account.IndexOf('\0') >= 0) throw Failure();
            uint sidLength=0, domainLength=0;
            if (LookupAccountNameW(null,account,null,ref sidLength,null,ref domainLength,out _) ||
                Marshal.GetLastWin32Error()!=122) throw Failure(); // ERROR_INSUFFICIENT_BUFFER
            var sid=new byte[sidLength];
            var domain=new System.Text.StringBuilder((int)domainLength);
            if (!LookupAccountNameW(null,account,sid,ref sidLength,domain,ref domainLength,out int use) ||
                use!=1) throw Failure(); // SidTypeUser
            return new SecurityIdentifier(sid,0).Value;
        }
        public static ProcessFacts Observe(SafeProcessHandle h, uint pid) {
            long created, exited, kernel, user; uint code;
            if (!GetProcessTimes(h,out created,out exited,out kernel,out user)) throw Failure();
            uint wait = WaitForSingleObject(h,0);
            if (wait != 0 && wait != 258) throw Failure();
            if (!GetExitCodeProcess(h,out code)) throw Failure();
            return new ProcessFacts { ProcessId=pid, CreationFileTime=created, Exited=wait==0, ExitCode=code };
        }
        public static ProcessFacts Lookup(uint pid) {
            using (var h = OpenProcess(0x00101000,false,pid)) {
                if (h.IsInvalid) {
                    if (Marshal.GetLastWin32Error()==87) return null; // PID absent, not access denied.
                    throw Failure();
                }
                return Observe(h,pid);
            }
        }
        public static ProcessFacts Wait(Process p, long expected, uint milliseconds, bool terminate) {
            return Wait(p,expected,milliseconds,terminate,30000);
        }
        public static ProcessFacts Wait(Process p, long expected, uint milliseconds, bool terminate, uint terminationMilliseconds) {
            var before = Observe(p.SafeHandle,(uint)p.Id);
            if (before.CreationFileTime != expected) throw Failure();
            uint wait = WaitForSingleObject(p.SafeHandle,milliseconds);
            if (wait==258 && terminate) {
                if (!TerminateProcess(p.SafeHandle,0xE0000001) && WaitForSingleObject(p.SafeHandle,0)!=0) throw Failure();
                wait = WaitForSingleObject(p.SafeHandle,terminationMilliseconds);
            }
            if (wait!=0) throw Failure();
            return Observe(p.SafeHandle,(uint)p.Id);
        }
        [StructLayout(LayoutKind.Sequential)] private struct Luid { public uint Low; public int High; }
        [StructLayout(LayoutKind.Sequential)] private struct Request { public uint Desired; public IntPtr Self, Types; public uint Count; public IntPtr Optional; }
        [StructLayout(LayoutKind.Sequential)] private struct Reply { public uint Count; public IntPtr Granted, Sacl, Error; }
        [DllImport("authz.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool AuthzInitializeResourceManager(uint flags, IntPtr a, IntPtr b, IntPtr c, string name, out IntPtr rm);
        [DllImport("authz.dll", SetLastError=true)]
        private static extern bool AuthzInitializeContextFromSid(uint flags, byte[] sid, IntPtr rm, IntPtr expires, Luid id, IntPtr args, out IntPtr context);
        [DllImport("authz.dll", SetLastError=true)]
        private static extern bool AuthzInitializeContextFromToken(uint flags, IntPtr token, IntPtr rm, IntPtr expires, Luid id, IntPtr args, out IntPtr context);
        [StructLayout(LayoutKind.Sequential)] private struct TokenGroup { public IntPtr Sid; public uint Attributes; }
        [StructLayout(LayoutKind.Sequential)] private struct SingleTokenGroup { public uint Count; public TokenGroup Group; }
        [DllImport("authz.dll", SetLastError=true)]
        private static extern bool AuthzGetInformationFromContext(IntPtr context, uint info, uint size, out uint needed, IntPtr buffer);
        [DllImport("authz.dll", SetLastError=true)]
        private static extern bool AuthzModifySids(IntPtr context, uint sidClass, ref uint operation, ref SingleTokenGroup group);
        [DllImport("authz.dll", SetLastError=true)]
        private static extern bool AuthzAccessCheck(uint flags, IntPtr context, ref Request request, IntPtr audit, byte[] sd, IntPtr optional, uint count, ref Reply reply, IntPtr results);
        [DllImport("authz.dll")] private static extern bool AuthzFreeContext(IntPtr context);
        [DllImport("authz.dll")] private static extern bool AuthzFreeResourceManager(IntPtr rm);
        [StructLayout(LayoutKind.Sequential)] private struct GenericMapping { public uint Read, Write, Execute, All; }
        [DllImport("advapi32.dll", SetLastError=true)]
        private static extern bool CreatePrivateObjectSecurityEx(byte[] parent, byte[] creator, out IntPtr child,
            IntPtr type, bool container, uint flags, IntPtr token, ref GenericMapping mapping);
        [DllImport("advapi32.dll")] private static extern bool DestroyPrivateObjectSecurity(ref IntPtr descriptor);
        [DllImport("advapi32.dll")] private static extern uint GetSecurityDescriptorLength(IntPtr descriptor);

        public static byte[] InheritedDescriptor(byte[] parent, string creatorSid, bool directory) {
            // For runner-created content, use the same token defaults and CREATOR OWNER/GROUP substitution as NTFS.
            using var runner=String.IsNullOrEmpty(creatorSid) ? WindowsIdentity.GetCurrent() : null;
            byte[] bytes=null;
            if (runner==null) {
                var owner=new SecurityIdentifier(creatorSid);
                var creator=new RawSecurityDescriptor(ControlFlags.DiscretionaryAclPresent,owner,owner,null,new RawAcl(2,0));
                bytes=new byte[creator.BinaryLength];
                creator.GetBinaryForm(bytes,0);
            }
            var mapping=new GenericMapping { Read=0x120089, Write=0x120116, Execute=0x1200a0, All=0x1f01ff };
            // SEF_DACL_AUTO_INHERIT | SEF_AVOID_PRIVILEGE_CHECK | SEF_AVOID_OWNER_CHECK (in-memory only).
            if (!CreatePrivateObjectSecurityEx(parent,bytes,out var child,IntPtr.Zero,directory,0x19,runner?.Token ?? IntPtr.Zero,ref mapping)) throw Failure();
            try {
                var descriptor=new byte[GetSecurityDescriptorLength(child)];
                Marshal.Copy(child,descriptor,0,descriptor.Length);
                return descriptor;
            } finally { DestroyPrivateObjectSecurity(ref child); }
        }

        private static void AddContextGroup(IntPtr context, string group) {
            var groupSid=new SecurityIdentifier(group);
            var bytes=new byte[groupSid.BinaryLength];
            groupSid.GetBinaryForm(bytes,0);
            var pinned=GCHandle.Alloc(bytes,GCHandleType.Pinned);
            try {
                var entry=new SingleTokenGroup { Count=1, Group=new TokenGroup { Sid=pinned.AddrOfPinnedObject(), Attributes=4 } }; // SE_GROUP_ENABLED
                uint replace=4; // AUTHZ_SID_OPERATION_REPLACE also adds a missing SID.
                if (!AuthzModifySids(context,2,ref replace,ref entry)) throw Failure(); // AuthzContextInfoGroupsSids
            } finally { pinned.Free(); }
        }

        private static void RemoveObservationGroups(IntPtr context) {
            const uint groups=2; // AuthzContextInfoGroupsSids
            if (AuthzGetInformationFromContext(context,groups,0,out uint size,IntPtr.Zero) || Marshal.GetLastWin32Error()!=122) throw Failure();
            int offset=(int)Marshal.OffsetOf<SingleTokenGroup>(nameof(SingleTokenGroup.Group));
            int stride=Marshal.SizeOf<TokenGroup>();
            var buffer=Marshal.AllocHGlobal(checked((int)size));
            try {
                if (!AuthzGetInformationFromContext(context,groups,size,out uint used,buffer) || used<offset) throw Failure();
                int count=Marshal.ReadInt32(buffer);
                if (count<0 || count>(used-offset)/stride) throw Failure();
                for (int i=0; i<count; i++) {
                    var group=Marshal.PtrToStructure<TokenGroup>(IntPtr.Add(buffer,offset+i*stride));
                    var sid=new SecurityIdentifier(group.Sid).Value;
                    // S4U can supply groups for its own logon and authentication package.
                    if (!(sid is "S-1-2-0" or "S-1-2-1" or "S-1-5-2" or "S-1-5-3" or "S-1-5-4" or "S-1-5-6" or "S-1-5-13" or "S-1-5-14") &&
                        !sid.StartsWith("S-1-5-5-",StringComparison.Ordinal) && !sid.StartsWith("S-1-5-64-",StringComparison.Ordinal) &&
                        !sid.StartsWith("S-1-18-",StringComparison.Ordinal)) continue;
                    var entry=new SingleTokenGroup { Count=1,Group=group };
                    uint delete=3; // AUTHZ_SID_OPERATION_DELETE
                    if (!AuthzModifySids(context,groups,ref delete,ref entry)) throw Failure();
                }
            } finally { Marshal.FreeHGlobal(buffer); }
        }

        private static uint Access(byte[] sd, string sid, bool deployment, string[] workerGroups) {
            var descriptor=new RawSecurityDescriptor(sd,0);
            bool mapped=false;
            if (descriptor.DiscretionaryAcl!=null) {
                foreach (var ace in descriptor.DiscretionaryAcl) {
                    if (!(ace is KnownAce rule) || (rule.AccessMask & unchecked((int)0xf0000000))==0) continue;
                    int rights=rule.AccessMask & 0x0fffffff;
                    if ((rule.AccessMask & unchecked((int)0x80000000))!=0) rights|=0x120089;
                    if ((rule.AccessMask & 0x40000000)!=0) rights|=0x120116;
                    if ((rule.AccessMask & 0x20000000)!=0) rights|=0x1200a0;
                    if ((rule.AccessMask & 0x10000000)!=0) rights|=0x1f01ff;
                    rule.AccessMask=rights;
                    mapped=true;
                }
            }
            if (mapped) {
                sd=new byte[descriptor.BinaryLength];
                descriptor.GetBinaryForm(sd,0);
            }
            IntPtr rm=IntPtr.Zero, context=IntPtr.Zero, granted=IntPtr.Zero, error=IntPtr.Zero;
            using (var identity=deployment ? WindowsIdentity.GetCurrent() : null) {
                try {
                    if (!AuthzInitializeResourceManager(1,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,"CLC read-only access observation",out rm)) throw Failure();
                    if (deployment) {
                        if (identity.User.Value!=sid || !AuthzInitializeContextFromToken(0,identity.Token,rm,IntPtr.Zero,new Luid(),IntPtr.Zero,out context)) throw Failure();
                    } else {
                        var user=new SecurityIdentifier(sid); byte[] data=new byte[user.BinaryLength]; user.GetBinaryForm(data,0);
                        // A local SAM account can use Authz's account group lookup on workgroup hosts without S4U.
                        // Require S4U for other identities and never request a SID-only context.
                        uint flags=4;
                        try {
                            var name=user.Translate(typeof(NTAccount)).Value;
                            if (name.StartsWith(Environment.MachineName+"\\",StringComparison.OrdinalIgnoreCase)) flags=0;
                        } catch (IdentityNotMappedException) { }
                        if (!AuthzInitializeContextFromSid(flags,data,rm,IntPtr.Zero,new Luid(),IntPtr.Zero,out context)) throw Failure();
                        RemoveObservationGroups(context);
                        foreach (string group in workerGroups) AddContextGroup(context,group);
                    }
                    granted=Marshal.AllocHGlobal(4); error=Marshal.AllocHGlobal(4);
                    Marshal.WriteInt32(granted,0); Marshal.WriteInt32(error,0);
                    var request=new Request { Desired=0x02000000 }; // MAXIMUM_ALLOWED
                    var reply=new Reply { Count=1,Granted=granted,Error=error };
                    if (!AuthzAccessCheck(0,context,ref request,IntPtr.Zero,sd,IntPtr.Zero,0,ref reply,IntPtr.Zero)) throw Failure();
                    int result=Marshal.ReadInt32(error);
                    if (result!=0 && result!=5) throw Failure();
                    return unchecked((uint)Marshal.ReadInt32(granted));
                } finally {
                    if (context!=IntPtr.Zero) AuthzFreeContext(context);
                    if (rm!=IntPtr.Zero) AuthzFreeResourceManager(rm);
                    if (granted!=IntPtr.Zero) Marshal.FreeHGlobal(granted);
                    if (error!=IntPtr.Zero) Marshal.FreeHGlobal(error);
                }
            }
        }
        public static uint AccessBounded(byte[] sd, string sid, bool deployment, params string[] workerGroups) {
            var task=Task.Run(()=>Access(sd,sid,deployment,workerGroups));
            if (!task.Wait(10000)) throw Failure();
            return task.GetAwaiter().GetResult();
        }
        private static async Task<byte[]> ReadBounded(Stream stream) {
            using (var memory=new MemoryStream()) {
                byte[] buffer=new byte[4096]; int count;
                while ((count=await stream.ReadAsync(buffer,0,buffer.Length))!=0) {
                    if (memory.Length+count>65536) throw Failure();
                    memory.Write(buffer,0,count);
                }
                return memory.ToArray();
            }
        }

        public static byte[] ListRuntimes(string executable) {
            if (!String.Equals(Path.GetFileName(executable),"dotnet.exe",StringComparison.OrdinalIgnoreCase)) throw Failure();
            var info=new ProcessStartInfo(executable) { UseShellExecute=false,CreateNoWindow=true,RedirectStandardOutput=true,RedirectStandardError=true,WorkingDirectory=Path.GetDirectoryName(executable) };
            info.Environment.Clear();
            string windows=Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            info.Environment["SystemRoot"]=windows; info.Environment["WINDIR"]=windows;
            info.ArgumentList.Add("--list-runtimes");
            using (var p=new Process { StartInfo=info }) {
                if (!p.Start()) throw Failure();
                var identity=Observe(p.SafeHandle,(uint)p.Id);
                var output=ReadBounded(p.StandardOutput.BaseStream);
                var errors=ReadBounded(p.StandardError.BaseStream);
                var all=Task.WhenAll(output,errors);
                try {
                    if (!all.Wait(30000) || !p.WaitForExit(1000) || p.ExitCode!=0) throw Failure();
                    return output.GetAwaiter().GetResult();
                } catch {
                    Wait(p,identity.CreationFileTime,0,true);
                    throw Failure();
                }
            }
        }
    }
}
'@
}

function Get-ClcProcessIdentity {
    param([Parameter(Mandatory)][Diagnostics.Process] $Process)
    try {
        $facts = [Clc.Host.Native]::Observe($Process.SafeHandle, [uint32] $Process.Id)
        return @{ processId=[long]$facts.ProcessId; creationUtc=[DateTime]::FromFileTimeUtc($facts.CreationFileTime).ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ', [Globalization.CultureInfo]::InvariantCulture) }
    } catch { Stop-ClcError Clc.HelperQuiescenceUnknown }
}

function Get-ClcNativeProcessObservation {
    param([long] $ProcessId, [string] $CreationUtc)
    Assert-ClcInteger $ProcessId 1 4294967295
    Assert-ClcTimestamp $CreationUtc -Native
    try {
        $facts = [Clc.Host.Native]::Lookup([uint32]$ProcessId)
        if ($null -eq $facts) { return 'Exited' }
        $expected = [DateTime]::ParseExact($CreationUtc,'yyyy-MM-ddTHH:mm:ss.fffffffZ',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal).ToFileTimeUtc()
        if ($facts.CreationFileTime -ne $expected) { return 'Exited' } # Reused PID: that exact old process is gone.
        if ($facts.Exited) { return 'Exited' }
        return 'Running'
    } catch { return 'Unknown' }
}

function Wait-ClcTrackedProcess {
    param([Parameter(Mandatory)][Diagnostics.Process] $Process, [string] $CreationUtc,
        [ValidateRange(0,30000)][int] $TimeoutMilliseconds = 30000,
        [ValidateRange(0,30000)][int] $TerminationMilliseconds = 30000)
    Assert-ClcTimestamp $CreationUtc -Native
    try {
        $expected = [DateTime]::ParseExact($CreationUtc,'yyyy-MM-ddTHH:mm:ss.fffffffZ',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal).ToFileTimeUtc()
        $facts = [Clc.Host.Native]::Wait($Process,$expected,[uint32]$TimeoutMilliseconds,$true,[uint32]$TerminationMilliseconds)
        return [long][BitConverter]::ToInt32([BitConverter]::GetBytes($facts.ExitCode),0)
    } catch { Stop-ClcError Clc.HelperQuiescenceUnknown }
}
