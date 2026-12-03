using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

static class Program
{
    const uint TOKEN_ASSIGN_PRIMARY = 0x0001;
    const uint TOKEN_DUPLICATE = 0x0002;
    const uint TOKEN_QUERY = 0x0008;
    const uint TOKEN_ADJUST_DEFAULT = 0x0080;
    const uint TOKEN_ADJUST_SESSIONID = 0x0100;
    const uint DISABLE_MAX_PRIVILEGE = 0x1;
    const uint LUA_TOKEN = 0x4;
    const uint LOGON_WITH_PROFILE = 0x1;
    const uint CREATE_UNICODE_ENVIRONMENT = 0x400;
    const uint WAIT_TIMEOUT = 258;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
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
    struct PROCESS_INFORMATION
    {
        public IntPtr process;
        public IntPtr thread;
        public uint processId;
        public uint threadId;
    }

    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll")]
    static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateProcess(IntPtr process, uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool CreateRestrictedToken(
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
    static extern bool CreateProcessWithTokenW(
        IntPtr token,
        uint logonFlags,
        string? applicationName,
        StringBuilder commandLine,
        uint creationFlags,
        IntPtr environment,
        string? currentDirectory,
        ref STARTUPINFO startupInfo,
        out PROCESS_INFORMATION processInformation);

    static string Quote(string value) => "\"" + value.Replace("\"", "\\\"") + "\"";

    static int Main(string[] args)
    {
        if (args.Length < 1) return 2;

        IntPtr source = IntPtr.Zero;
        IntPtr limited = IntPtr.Zero;
        PROCESS_INFORMATION process = default;
        try
        {
            uint access = TOKEN_ASSIGN_PRIMARY | TOKEN_DUPLICATE | TOKEN_QUERY |
                          TOKEN_ADJUST_DEFAULT | TOKEN_ADJUST_SESSIONID;
            if (!OpenProcessToken(GetCurrentProcess(), access, out source))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            if (!CreateRestrictedToken(
                source,
                DISABLE_MAX_PRIVILEGE | LUA_TOKEN,
                0, IntPtr.Zero,
                0, IntPtr.Zero,
                0, IntPtr.Zero,
                out limited))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            var startup = new STARTUPINFO { cb = Marshal.SizeOf<STARTUPINFO>() };
            var command = new StringBuilder(string.Join(" ", args.Select(Quote)));

            if (!CreateProcessWithTokenW(
                limited,
                LOGON_WITH_PROFILE,
                null,
                command,
                CREATE_UNICODE_ENVIRONMENT,
                IntPtr.Zero,
                null,
                ref startup,
                out process))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            uint wait = WaitForSingleObject(process.process, 30000);
            if (wait == WAIT_TIMEOUT)
            {
                TerminateProcess(process.process, 124);
                WaitForSingleObject(process.process, 5000);
                return 124;
            }

            if (wait != 0)
                throw new Win32Exception(Marshal.GetLastWin32Error());

            if (!GetExitCodeProcess(process.process, out uint code))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            return unchecked((int)code);
        }
        finally
        {
            if (process.thread != IntPtr.Zero) CloseHandle(process.thread);
            if (process.process != IntPtr.Zero) CloseHandle(process.process);
            if (limited != IntPtr.Zero) CloseHandle(limited);
            if (source != IntPtr.Zero) CloseHandle(source);
        }
    }
}
