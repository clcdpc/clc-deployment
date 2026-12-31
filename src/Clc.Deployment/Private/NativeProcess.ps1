# Windows account lookup distinguishes users from groups and aliases.
if ($null -eq ('Clc.Host.Account' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

namespace Clc.Host {
    public static class Account {
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
        private static extern bool LookupAccountNameW(string system, string account, [Out] byte[] sid, ref uint sidLength,
            StringBuilder domain, ref uint domainLength, out int use);

        public static string ResolveUserSid(string account) {
            uint sidLength=0, domainLength=0;
            if (LookupAccountNameW(null,account,null,ref sidLength,null,ref domainLength,out _) ||
                Marshal.GetLastWin32Error()!=122) throw new Win32Exception();
            var sid=new byte[sidLength];
            if (!LookupAccountNameW(null,account,sid,ref sidLength,new StringBuilder((int)domainLength),ref domainLength,out int use))
                throw new Win32Exception();
            if (use!=1) throw new ArgumentException("A Windows user account is required.");
            return new SecurityIdentifier(sid,0).Value;
        }
    }
}
'@
}

if ($null -eq ('Clc.Lifecycle.V2.NativeProcess' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace Clc.Lifecycle.V2 {
    public sealed record ProcessOutput(byte[] Bytes, bool Overflow, int ExitCode);

    public static class NativeProcess {
        private const int BasicAccounting = 1, ExtendedLimit = 9;
        private const int HandleList = 0x20002, JobList = 0x2000D;
        private const uint KillOnJobClose = 0x2000, UseStdHandles = 0x100;
        private const uint NoWindow = 0x08000000, ExtendedStartup = 0x80000, UnicodeEnvironment = 0x400;
        private const uint WaitObject = 0, WaitTimeout = 258;

        [StructLayout(LayoutKind.Sequential)]
        private struct BasicLimits {
            private long processTime, jobTime;
            public uint Flags;
            private nuint minWorkingSet, maxWorkingSet;
            private uint activeProcessLimit;
            private nuint affinity;
            private uint priorityClass, schedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ExtendedLimits {
            public BasicLimits Basic;
            private ulong readOps, writeOps, otherOps, readBytes, writeBytes, otherBytes;
            private nuint processMemory, jobMemory, peakProcessMemory, peakJobMemory;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct Accounting {
            private long userTime, kernelTime, periodUserTime, periodKernelTime;
            private uint pageFaults, totalProcesses;
            public uint ActiveProcesses;
            private uint terminatedProcesses;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct StartupInfo {
            public uint Size;
            private IntPtr reserved, desktop, title;
            private uint x, y, width, height, columns, rows, fill;
            public uint Flags;
            private ushort showWindow, reservedBytes;
            private IntPtr reservedData;
            public IntPtr Input, Output, Error;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct StartupInfoEx {
            public StartupInfo Info;
            public IntPtr Attributes;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessInfo {
            public IntPtr Process, Thread;
            private uint processId, threadId;
        }

        [DllImport("kernel32.dll", ExactSpelling=true, SetLastError=true)]
        private static extern SafeFileHandle CreateJobObjectW(IntPtr attributes, IntPtr name);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref ExtendedLimits info, int size);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool QueryInformationJobObject(SafeFileHandle job, int kind, out Accounting info, int size, IntPtr returned);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool TerminateJobObject(SafeFileHandle job, uint exitCode);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref nuint size);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr key, IntPtr value, nuint size,
            IntPtr previous, IntPtr returned);
        [DllImport("kernel32.dll")]
        private static extern void DeleteProcThreadAttributeList(IntPtr list);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
        private static extern bool CreateProcessW(string executable, StringBuilder command, IntPtr processAttributes, IntPtr threadAttributes,
            bool inheritHandles, uint flags, IntPtr environment, string directory, ref StartupInfoEx startup, out ProcessInfo process);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern uint WaitForSingleObject(SafeFileHandle handle, uint milliseconds);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetExitCodeProcess(SafeFileHandle process, out int exitCode);

        private static void StopJob(SafeFileHandle job) {
            uint ActiveProcesses() {
                if (!QueryInformationJobObject(job, BasicAccounting, out var counts, Marshal.SizeOf<Accounting>(), IntPtr.Zero))
                    throw new Win32Exception();
                return counts.ActiveProcesses;
            }

            if (ActiveProcesses()==0) return;
            if (!TerminateJobObject(job, 1)) throw new Win32Exception();
            var clock=Stopwatch.StartNew();
            while (ActiveProcesses()!=0) {
                if (clock.ElapsedMilliseconds>=5000) throw new TimeoutException("Could not confirm helper job shutdown.");
                Thread.Sleep(10);
            }
        }

        private static string Quote(string value) {
            if (value.Contains('"') || value.Contains('\0')) throw new ArgumentException("Invalid helper argument.");
            return "\"" + value + new string('\\', value.Length-value.TrimEnd('\\').Length) + "\"";
        }

        private static string WindowsEnvironment() {
            string windows=Path.GetDirectoryName(Environment.SystemDirectory);
            if (!Path.IsPathFullyQualified(windows)) { throw new ArgumentException("Windows directory unavailable."); }
            // StringToHGlobalUni supplies the second terminating NUL.
            return $"SystemRoot={windows}\0WINDIR={windows}\0";
        }

        private static SafeFileHandle Start(string executable, string[] args, SafeFileHandle job, IntPtr input, IntPtr output, IntPtr error,
            string environmentBlock) {
            var command=new StringBuilder(Quote(executable));
            foreach (var arg in args) command.Append(' ').Append(Quote(arg));
            string directory=Path.GetDirectoryName(Path.IsPathFullyQualified(args[0]) ? args[0] : executable);
            nuint size=0;
            InitializeProcThreadAttributeList(IntPtr.Zero, 2, 0, ref size);
            if (size==0) throw new Win32Exception();
            IntPtr attributes=IntPtr.Zero, values=IntPtr.Zero, environment=IntPtr.Zero;
            bool initialized=false;
            try {
                attributes=Marshal.AllocHGlobal(checked((int)size));
                values=Marshal.AllocHGlobal(4*IntPtr.Size);
                environment=Marshal.StringToHGlobalUni(environmentBlock);
                if (!InitializeProcThreadAttributeList(attributes, 2, 0, ref size)) throw new Win32Exception();
                initialized=true;
                Marshal.WriteIntPtr(values, 0, input);
                Marshal.WriteIntPtr(values, IntPtr.Size, output);
                Marshal.WriteIntPtr(values, 2*IntPtr.Size, error);
                IntPtr jobValue=IntPtr.Add(values, 3*IntPtr.Size);
                Marshal.WriteIntPtr(jobValue, job.DangerousGetHandle());
                // Windows assigns the job during creation, before any validator instructions can run.
                if (!UpdateProcThreadAttribute(attributes, 0, (IntPtr)HandleList, values, (nuint)(3*IntPtr.Size), IntPtr.Zero, IntPtr.Zero) ||
                    !UpdateProcThreadAttribute(attributes, 0, (IntPtr)JobList, jobValue, (nuint)IntPtr.Size, IntPtr.Zero, IntPtr.Zero))
                    throw new Win32Exception();
                var startup=new StartupInfoEx {
                    Info=new StartupInfo { Size=(uint)Marshal.SizeOf<StartupInfoEx>(), Flags=UseStdHandles, Input=input, Output=output, Error=error },
                    Attributes=attributes
                };
                if (!CreateProcessW(executable, command, IntPtr.Zero, IntPtr.Zero, true, NoWindow|ExtendedStartup|UnicodeEnvironment,
                    environment, directory, ref startup, out var process)) throw new Win32Exception();
                using var thread=new SafeFileHandle(process.Thread, true);
                return new SafeFileHandle(process.Process, true);
            } finally {
                if (initialized) DeleteProcThreadAttributeList(attributes);
                Marshal.FreeHGlobal(environment);
                Marshal.FreeHGlobal(values);
                Marshal.FreeHGlobal(attributes);
            }
        }

        private static async Task<byte[]> Read(Stream source, int limit) {
            using var buffer=new MemoryStream();
            var chunk=new byte[4096];
            int count;
            while ((count=await source.ReadAsync(chunk, 0, chunk.Length).ConfigureAwait(false))>0) {
                if (buffer.Length+count>limit) return null;
                buffer.Write(chunk, 0, count);
            }
            return buffer.ToArray();
        }

        public static ProcessOutput Run(string executable, string[] args, int limit, int milliseconds, CancellationToken cancellation=default) =>
            RunCore(executable, args, limit, milliseconds, cancellation, WindowsEnvironment());

        public static Task<ProcessOutput> RunValidationAsync(string executable, string[] args, string programData, int limit, int milliseconds,
            CancellationToken cancellation) {
            if (string.IsNullOrEmpty(programData) || !Path.IsPathFullyQualified(programData) || programData.Contains('\0')) {
                throw new ArgumentException("Invalid ProgramData directory.");
            }
            string block=$"ProgramData={programData}\0" + WindowsEnvironment();
            return Task.Run(() => RunCore(executable, args, limit, milliseconds, cancellation, block), cancellation);
        }

        private static ProcessOutput RunCore(string executable, string[] args, int limit, int milliseconds, CancellationToken cancellation,
            string environmentBlock) {
            cancellation.ThrowIfCancellationRequested();
            var clock=Stopwatch.StartNew();
            using var job=CreateJobObjectW(IntPtr.Zero, IntPtr.Zero);
            var limits=new ExtendedLimits { Basic=new BasicLimits { Flags=KillOnJobClose } };
            if (job.IsInvalid || !SetInformationJobObject(job, ExtendedLimit, ref limits, Marshal.SizeOf<ExtendedLimits>()))
                throw new Win32Exception();
            using var input=new AnonymousPipeServerStream(PipeDirection.Out, HandleInheritability.Inheritable);
            using var output=new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);
            using var errors=new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);
            using var process=Start(executable, args, job, input.ClientSafePipeHandle.DangerousGetHandle(),
                output.ClientSafePipeHandle.DangerousGetHandle(), errors.ClientSafePipeHandle.DangerousGetHandle(), environmentBlock);
            try {
                input.DisposeLocalCopyOfClientHandle();
                input.Dispose();
                output.DisposeLocalCopyOfClientHandle();
                errors.DisposeLocalCopyOfClientHandle();
                var stdout=Read(output, limit);
                var stderr=Read(errors, limit);
                int? exitCode=null;
                while (true) {
                    cancellation.ThrowIfCancellationRequested();
                    int wait=(int)Math.Min(25, milliseconds-clock.ElapsedMilliseconds);
                    if (wait<=0) throw new TimeoutException("Helper exceeded its time limit.");
                    if ((stdout.IsCompleted && stdout.GetAwaiter().GetResult()==null) ||
                        (stderr.IsCompleted && stderr.GetAwaiter().GetResult()==null))
                        return new ProcessOutput(Array.Empty<byte>(), true, -1);

                    if (exitCode.HasValue) {
                        if (stdout.IsCompleted && stderr.IsCompleted)
                            return new ProcessOutput(stdout.GetAwaiter().GetResult(), false, exitCode.Value);
                        cancellation.WaitHandle.WaitOne(wait);
                    } else {
                        uint result=WaitForSingleObject(process, (uint)wait);
                        if (result==WaitObject) {
                            if (!GetExitCodeProcess(process, out int code)) throw new Win32Exception();
                            exitCode=code;
                            process.Dispose();
                            StopJob(job); // Descendants can keep the output pipes open after the parent exits.
                        } else if (result!=WaitTimeout) {
                            throw new Win32Exception();
                        }
                    }
                }
            } finally {
                process.Dispose();
                StopJob(job);
            }
        }
    }
}
'@
}
