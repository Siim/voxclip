using System.Diagnostics;
using System.IO.Pipes;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace VoxClip.Core.Services.Process;

public sealed partial class ProcessRunner
{
    private static partial class NativeWindows
    {
        private const int HandleList = 0x00020002, JobList = 0x0002000D;
        private const uint ExtendedStartupInfoPresent = 0x00080000, CreateNoWindow = 0x08000000,
            CreateUnicodeEnvironment = 0x00000400, UseStdHandles = 0x00000100;
        private static readonly object? ManagedCreateProcessLock = FindManagedCreateProcessLock();

        private static object? FindManagedCreateProcessLock()
        {
            var field = typeof(System.Diagnostics.Process).GetField("s_createProcessLock", BindingFlags.NonPublic | BindingFlags.Static);
            return field is { IsInitOnly: true } && field.FieldType == typeof(object) ? field.GetValue(null) : null;
        }

        [SupportedOSPlatform("windows")]
        internal static Child Start(ProcessRequest request, Action? checkLaunchDeadline)
        {
            var launchLock = ManagedCreateProcessLock ?? throw new IOException("Could not safely launch a Windows process with redirected pipes.");
            var commandLine = new StringBuilder();
            AppendArgument(commandLine, request.Executable);
            foreach (var argument in request.Arguments) { commandLine.Append(' '); AppendArgument(commandLine, argument); }
            var environment = EnvironmentBlock(request.Environment);

            // Share .NET's CreateProcess lock so another Process.Start cannot inherit these pipe ends.
            lock (launchLock)
            {
                checkLaunchDeadline?.Invoke();
                var job = CreateJob();
                AnonymousPipeServerStream? input = null, output = null, error = null;
                try
                {
                    input = new(PipeDirection.Out, HandleInheritability.Inheritable);
                    output = new(PipeDirection.In, HandleInheritability.Inheritable);
                    error = new(PipeDirection.In, HandleInheritability.Inheritable);
                    var handles = new[] { input.ClientSafePipeHandle.DangerousGetHandle(), output.ClientSafePipeHandle.DangerousGetHandle(),
                        error.ClientSafePipeHandle.DangerousGetHandle() };
                    var process = Launch(request, commandLine, environment, handles, job, checkLaunchDeadline);
                    return new(input, output, error, 0, null, process, job);
                }
                catch
                {
                    job.Dispose(); input?.Dispose(); output?.Dispose(); error?.Dispose();
                    throw;
                }
                finally
                {
                    input?.DisposeLocalCopyOfClientHandle();
                    output?.DisposeLocalCopyOfClientHandle();
                    error?.DisposeLocalCopyOfClientHandle();
                }
            }
        }

        private static SafeFileHandle Launch(ProcessRequest request, StringBuilder commandLine, string? environment, nint[] handles,
            SafeFileHandle job, Action? checkLaunchDeadline)
        {
            nuint size = 0;
            InitializeProcThreadAttributeList(0, 2, 0, ref size);
            if (size == 0) throw new IOException("Could not prepare the process job.");
            var attributes = Marshal.AllocHGlobal(checked((nint)size));
            GCHandle pipes = default, jobs = default;
            nint block = 0;
            var initialized = false;
            try
            {
                initialized = InitializeProcThreadAttributeList(attributes, 2, 0, ref size);
                if (!initialized) throw new IOException("Could not prepare the process job.");
                pipes = GCHandle.Alloc(handles, GCHandleType.Pinned);
                jobs = GCHandle.Alloc(new[] { job.DangerousGetHandle() }, GCHandleType.Pinned);
                AddAttribute(attributes, HandleList, pipes, handles.Length);
                AddAttribute(attributes, JobList, jobs, 1);
                var startup = new StartupInfoEx
                {
                    Info = new StartupInfo { Size = (uint)Marshal.SizeOf<StartupInfoEx>(), Flags = UseStdHandles,
                        StandardInput = handles[0], StandardOutput = handles[1], StandardError = handles[2] },
                    AttributeList = attributes
                };
                if (environment is not null) block = Marshal.StringToHGlobalUni(environment);
                checkLaunchDeadline?.Invoke();
                if (!CreateProcessW(request.Executable, commandLine, 0, 0, true,
                    ExtendedStartupInfoPresent | CreateNoWindow | CreateUnicodeEnvironment, block, request.WorkingDirectory, ref startup, out var process))
                    throw new IOException("Could not start the process.");
                using var thread = new SafeFileHandle(process.Thread, ownsHandle: true);
                return new SafeFileHandle(process.Process, ownsHandle: true);
            }
            finally
            {
                if (initialized) DeleteProcThreadAttributeList(attributes);
                if (jobs.IsAllocated) jobs.Free();
                if (pipes.IsAllocated) pipes.Free();
                Marshal.FreeHGlobal(block);
                Marshal.FreeHGlobal(attributes);
            }
        }

        private static void AddAttribute(nint attributes, int attribute, GCHandle value, int count)
        {
            if (!UpdateProcThreadAttribute(attributes, 0, (nuint)attribute, value.AddrOfPinnedObject(), (nuint)(count * IntPtr.Size), 0, 0))
                throw new IOException("Could not prepare the process job.");
        }

        private static void AppendArgument(StringBuilder commandLine, string argument)
        {
            if (argument.Contains('\0')) throw new ArgumentException("Process arguments cannot contain NUL.");
            commandLine.Append('"');
            var backslashes = 0;
            foreach (var character in argument)
            {
                if (character == '\\') { backslashes++; continue; }
                commandLine.Append('\\', character == '"' ? 2 * backslashes + 1 : backslashes).Append(character);
                backslashes = 0;
            }
            commandLine.Append('\\', 2 * backslashes).Append('"');
        }

        private static string? EnvironmentBlock(IReadOnlyDictionary<string, string?>? overrides)
        {
            if (overrides is null || overrides.Count == 0) return null;
            var environment = new ProcessStartInfo().Environment;
            foreach (var pair in overrides)
                if (pair.Value is null) environment.Remove(pair.Key); else environment[pair.Key] = pair.Value;
            return string.Concat(environment.OrderBy(pair => pair.Key, StringComparer.OrdinalIgnoreCase)
                .Select(pair => $"{pair.Key}={pair.Value}\0")) + "\0";
        }

        internal static async Task<int> WaitAsync(SafeFileHandle process)
        {
            const uint waitTimeout = 258;
            uint result;
            while ((result = WaitForSingleObject(process, 0)) == waitTimeout) await Task.Delay(20).ConfigureAwait(false);
            if (result != 0 || !GetExitCodeProcess(process, out var exitCode)) throw new IOException("Could not wait for the process.");
            return exitCode;
        }

        [StructLayout(LayoutKind.Sequential)] private struct StartupInfo
        {
            internal uint Size;
            internal nint Reserved, Desktop, Title;
            internal uint X, Y, XSize, YSize, XCountChars, YCountChars, FillAttribute, Flags;
            internal ushort ShowWindow, ReservedSize;
            internal nint ReservedData, StandardInput, StandardOutput, StandardError;
        }

        [StructLayout(LayoutKind.Sequential)] private struct StartupInfoEx { internal StartupInfo Info; internal nint AttributeList; }
        [StructLayout(LayoutKind.Sequential)] private struct ProcessInformation { internal nint Process, Thread; internal uint ProcessId, ThreadId; }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CreateProcessW(string application, StringBuilder commandLine, nint processAttributes, nint threadAttributes,
            [MarshalAs(UnmanagedType.Bool)] bool inheritHandles, uint flags, nint environment, string directory,
            ref StartupInfoEx startup, out ProcessInformation process);

        [DllImport("kernel32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool InitializeProcThreadAttributeList(nint list, int count, int flags, ref nuint size);
        [DllImport("kernel32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool UpdateProcThreadAttribute(nint list, uint flags, nuint attribute, nint value, nuint size, nint previous, nint returnedSize);
        [DllImport("kernel32.dll")] private static extern void DeleteProcThreadAttributeList(nint list);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(SafeFileHandle handle, uint milliseconds);
        [DllImport("kernel32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetExitCodeProcess(SafeFileHandle process, out int exitCode);
    }
}
