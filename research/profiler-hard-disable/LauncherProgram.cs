using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

internal static class Program
{
    private const uint TokenAssignPrimary = 0x0001;
    private const uint TokenDuplicate = 0x0002;
    private const uint TokenQuery = 0x0008;
    private const uint TokenAdjustDefault = 0x0080;
    private const uint TokenAdjustSessionId = 0x0100;
    private const uint DisableMaxPrivilege = 0x1;
    private const uint LuaToken = 0x4;
    private const uint CreateUnicodeEnvironment = 0x400;
    private const uint WaitTimeout = 258;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo
    {
        public int cb;
        public string? reserved;
        public string? desktop;
        public string? title;
        public int x;
        public int y;
        public int xSize;
        public int ySize;
        public int xCountChars;
        public int yCountChars;
        public int fillAttribute;
        public int flags;
        public short showWindow;
        public short reserved2Count;
        public IntPtr reserved2;
        public IntPtr stdInput;
        public IntPtr stdOutput;
        public IntPtr stdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public IntPtr process;
        public IntPtr thread;
        public uint processId;
        public uint threadId;
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll")]
    private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr process, uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool CreateRestrictedToken(
        IntPtr existingToken,
        uint flags,
        uint disableSidCount,
        IntPtr sidsToDisable,
        uint deletePrivilegeCount,
        IntPtr privilegesToDelete,
        uint restrictedSidCount,
        IntPtr sidsToRestrict,
        out IntPtr newToken);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CreateProcessWithTokenW(
        IntPtr token,
        uint logonFlags,
        string? applicationName,
        StringBuilder commandLine,
        uint creationFlags,
        IntPtr environment,
        string? currentDirectory,
        ref StartupInfo startupInfo,
        out ProcessInformation processInformation);

    private static string Quote(string value) => "\"" + value.Replace("\"", "\\\"") + "\"";

    private static void Log(string text)
    {
        string? path = Environment.GetEnvironmentVariable("ZDB_LAUNCHER_LOG");
        if (!string.IsNullOrEmpty(path))
        {
            File.AppendAllText(path, $"{DateTimeOffset.UtcNow:O} {text}\r\n");
        }
    }

    private static int Main(string[] args)
    {
        if (args.Length < 1) return 2;

        IntPtr source = IntPtr.Zero;
        IntPtr limited = IntPtr.Zero;
        ProcessInformation process = default;
        try
        {
            Log($"LAUNCHER_BEGIN app={args[0]} argc={args.Length}");
            uint access = TokenAssignPrimary | TokenDuplicate | TokenQuery |
                          TokenAdjustDefault | TokenAdjustSessionId;
            if (!OpenProcessToken(GetCurrentProcess(), access, out source))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Log("OPEN_PROCESS_TOKEN_OK=1");

            if (!CreateRestrictedToken(
                source,
                DisableMaxPrivilege | LuaToken,
                0, IntPtr.Zero,
                0, IntPtr.Zero,
                0, IntPtr.Zero,
                out limited))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Log("CREATE_RESTRICTED_TOKEN_OK=1");

            var startup = new StartupInfo { cb = Marshal.SizeOf<StartupInfo>() };
            var command = new StringBuilder(string.Join(" ", args.Select(Quote)));
            string? currentDirectory = Path.GetDirectoryName(Path.GetFullPath(args[0]));

            if (!CreateProcessWithTokenW(
                limited,
                0,
                Path.GetFullPath(args[0]),
                command,
                CreateUnicodeEnvironment,
                IntPtr.Zero,
                currentDirectory,
                ref startup,
                out process))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Log($"CREATE_PROCESS_OK=1 childPid={process.processId}");

            uint wait = WaitForSingleObject(process.process, 30000);
            Log($"WAIT_RESULT={wait}");
            if (wait == WaitTimeout)
            {
                TerminateProcess(process.process, 124);
                WaitForSingleObject(process.process, 5000);
                Log("CHILD_TIMEOUT_KILLED=1");
                return 124;
            }

            if (wait != 0)
                throw new Win32Exception(Marshal.GetLastWin32Error());

            if (!GetExitCodeProcess(process.process, out uint code))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Log($"CHILD_EXIT_CODE={code}");
            return unchecked((int)code);
        }
        catch (Exception ex)
        {
            Log($"LAUNCHER_EXCEPTION={ex.GetType().FullName}:{ex.Message}");
            return 90;
        }
        finally
        {
            if (process.thread != IntPtr.Zero) CloseHandle(process.thread);
            if (process.process != IntPtr.Zero) CloseHandle(process.process);
            if (limited != IntPtr.Zero) CloseHandle(limited);
            if (source != IntPtr.Zero) CloseHandle(source);
            Log("LAUNCHER_FINALLY=1");
        }
    }
}
