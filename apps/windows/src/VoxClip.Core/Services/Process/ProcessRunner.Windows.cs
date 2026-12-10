using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace VoxClip.Core.Services.Process;

public sealed partial class ProcessRunner
{
    private static class WindowsLaunch
    {
        private const uint Suspended = 0x4, UnicodeEnvironment = 0x400, ExtendedStartup = 0x80000, NoWindow = 0x08000000;
        private const int UseStdHandles = 0x100, HandleList = 0x20002;

        internal static Child Start(ProcessStartInfo start, Action<SafeFileHandle, IntPtr> attachJob, CancellationToken ct)
        {
            using var input = new RedirectedPipe(childReads: true);
            using var output = new RedirectedPipe(childReads: false);
            using var error = new RedirectedPipe(childReads: false);
            var handles = new[] { input.Child.DangerousGetHandle(), output.Child.DangerousGetHandle(), error.Child.DangerousGetHandle() };
            GCHandle handlesPin = default;
            IntPtr environment = IntPtr.Zero;
            IntPtr attributes = IntPtr.Zero;
            var initialized = false;
            var job = NativeWindows.CreateJob();
            try
            {
                handlesPin = GCHandle.Alloc(handles, GCHandleType.Pinned);
                environment = Marshal.StringToHGlobalUni(string.Join('\0', start.Environment.OrderBy(entry => entry.Key, StringComparer.OrdinalIgnoreCase)
                    .Select(entry => $"{entry.Key}={entry.Value}")) + "\0\0");
                nuint size = 0;
                InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
                attributes = Marshal.AllocHGlobal(checked((int)size));
                if (!InitializeProcThreadAttributeList(attributes, 1, 0, ref size)) throw StartError();
                initialized = true;
                if (!UpdateProcThreadAttribute(attributes, 0, HandleList, handlesPin.AddrOfPinnedObject(), (nuint)(IntPtr.Size * handles.Length), IntPtr.Zero, IntPtr.Zero))
                    throw StartError();
                var startup = new StartupInfoEx
                {
                    Info = new() { Size = Marshal.SizeOf<StartupInfoEx>(), Flags = UseStdHandles, Input = handles[0], Output = handles[1], Error = handles[2] },
                    Attributes = attributes,
                };
                var command = new StringBuilder(string.Join(' ', start.ArgumentList.Prepend(start.FileName).Select(Quote)));
                ct.ThrowIfCancellationRequested();
                if (!CreateProcessW(start.FileName, command, IntPtr.Zero, IntPtr.Zero, true, Suspended | UnicodeEnvironment | ExtendedStartup | NoWindow,
                        environment, start.WorkingDirectory, ref startup, out var created)) throw StartError();
                using var processHandle = new SafeFileHandle(created.Process, ownsHandle: true);
                using var threadHandle = new SafeFileHandle(created.Thread, ownsHandle: true);
                try
                {
                    attachJob(job, created.Process);
                    var process = System.Diagnostics.Process.GetProcessById(created.ProcessId);
                    var child = new Child(input.Parent, output.Parent, error.Parent, created.ProcessId, process, job);
                    try
                    {
                        ct.ThrowIfCancellationRequested();
                        if (ResumeThread(threadHandle) != 1) throw StartError();
                        input.Transferred = output.Transferred = error.Transferred = true;
                        return child;
                    }
                    catch { process.Dispose(); throw; }
                }
                catch { TerminateProcess(processHandle, 1); throw; }
            }
            catch { job.Dispose(); throw; }
            finally
            {
                if (initialized) DeleteProcThreadAttributeList(attributes);
                Marshal.FreeHGlobal(attributes);
                Marshal.FreeHGlobal(environment);
                if (handlesPin.IsAllocated) handlesPin.Free();
            }
        }

        private static IOException StartError() => new("Could not start the process.");

        private static string Quote(string argument)
        {
            if (argument.Length != 0 && !argument.Contains(' ') && !argument.Contains('\t') && !argument.Contains('"')) return argument;
            var result = new StringBuilder("\"");
            var backslashes = 0;
            foreach (var character in argument)
            {
                if (character == '\\') { backslashes++; continue; }
                result.Append('\\', character == '"' ? backslashes * 2 + 1 : backslashes).Append(character);
                backslashes = 0;
            }
            return result.Append('\\', backslashes * 2).Append('"').ToString();
        }

        private sealed class RedirectedPipe : IDisposable
        {
            internal SafeFileHandle Child { get; }
            internal FileStream Parent { get; }
            internal bool Transferred { get; set; }

            internal RedirectedPipe(bool childReads)
            {
                var security = new SecurityAttributes { Size = Marshal.SizeOf<SecurityAttributes>(), Inherit = 1 };
                var success = CreatePipe(out var read, out var write, ref security, 0);
                var parent = childReads ? write : read;
                Child = childReads ? read : write;
                try
                {
                    if (!success || !SetHandleInformation(parent, 1, 0)) throw StartError();
                    Parent = new FileStream(parent, childReads ? FileAccess.Write : FileAccess.Read);
                }
                catch { read.Dispose(); write.Dispose(); throw; }
            }

            public void Dispose()
            {
                Child.Dispose();
                if (!Transferred) Parent.Dispose();
            }
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct SecurityAttributes { internal int Size; internal IntPtr Descriptor; internal int Inherit; }
        [StructLayout(LayoutKind.Sequential)]
        private struct StartupInfo
        {
            internal int Size;
            internal IntPtr Reserved, Desktop, Title;
            internal int X, Y, XSize, YSize, XCount, YCount, Fill, Flags;
            internal short ShowWindow, ReservedSize;
            internal IntPtr ReservedBytes, Input, Output, Error;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct StartupInfoEx { internal StartupInfo Info; internal IntPtr Attributes; }
        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessInformation { internal IntPtr Process, Thread; internal int ProcessId, ThreadId; }

        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool CreatePipe(out SafeFileHandle read, out SafeFileHandle write, ref SecurityAttributes attributes, uint size);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetHandleInformation(SafeFileHandle handle, uint mask, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref nuint size);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, nint attribute, IntPtr value, nuint size, IntPtr previous, IntPtr returnedSize);
        [DllImport("kernel32.dll")] private static extern void DeleteProcThreadAttributeList(IntPtr list);
        [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateProcessW(string application, StringBuilder command, IntPtr processAttributes, IntPtr threadAttributes,
            bool inherit, uint flags, IntPtr environment, string directory, ref StartupInfoEx startup, out ProcessInformation created);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern uint ResumeThread(SafeFileHandle thread);
        [DllImport("kernel32.dll")] private static extern bool TerminateProcess(SafeFileHandle process, uint code);
    }
}
