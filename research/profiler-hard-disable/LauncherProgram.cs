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
    private const uint MaximumAllowed = 0x02000000;
    private const uint CreateUnicodeEnvironment = 0x00000400;
    private const uint SeGroupIntegrity = 0x00000020;
    private const uint WaitTimeout = 258;
    private const int SecurityImpersonation = 2;
    private const int TokenPrimary = 1;
    private const int TokenIntegrityLevel = 25;

    [StructLayout(LayoutKind.Sequential)]
    private struct SecurityAttributes
    {
        public int length;
        public IntPtr securityDescriptor;
        public int inheritHandle;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SidAndAttributes
    {
        public IntPtr sid;
        public uint attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TokenMandatoryLabel
    {
        public SidAndAttributes label;
    }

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

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LocalFree(IntPtr memory);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool DuplicateTokenEx(
        IntPtr existingToken,
        uint desiredAccess,
        IntPtr tokenAttributes,
        int impersonationLevel,
        int tokenType,
        out IntPtr newToken);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(
        IntPtr token,
        int tokenInformationClass,
        IntPtr tokenInformation,
        int tokenInformationLength);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool ConvertStringSidToSidW(string stringSid, out IntPtr sid);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern uint GetLengthSid(IntPtr sid);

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

    private static void SetMediumIntegrity(IntPtr token)
    {
        if (!ConvertStringSidToSidW("S-1-16-8192", out IntPtr mediumSid))
            throw new Win32Exception(Marshal.GetLastWin32Error());

        IntPtr labelBuffer = IntPtr.Zero;
        try
        {
            var label = new TokenMandatoryLabel
            {
                label = new SidAndAttributes
                {
                    sid = mediumSid,
                    attributes = SeGroupIntegrity
                }
            };

            int structureSize = Marshal.SizeOf<TokenMandatoryLabel>();
            int informationSize = checked(structureSize + (int)GetLengthSid(mediumSid));
            labelBuffer = Marshal.AllocHGlobal(structureSize);
            Marshal.StructureToPtr(label, labelBuffer, false);

            if (!SetTokenInformation(token, TokenIntegrityLevel, labelBuffer, informationSize))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally
        {
            if (labelBuffer != IntPtr.Zero) Marshal.FreeHGlobal(labelBuffer);
            if (mediumSid != IntPtr.Zero) LocalFree(mediumSid);
        }
    }

    private static int Main(string[] args)
    {
        if (args.Length < 1) return 2;

        IntPtr source = IntPtr.Zero;
        IntPtr medium = IntPtr.Zero;
        ProcessInformation process = default;
        try
        {
            Log($"LAUNCHER_BEGIN app={args[0]} argc={args.Length}");
            uint access = TokenAssignPrimary | TokenDuplicate | TokenQuery |
                          TokenAdjustDefault | TokenAdjustSessionId;
            if (!OpenProcessToken(GetCurrentProcess(), access, out source))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Log("OPEN_PROCESS_TOKEN_OK=1");

            if (!DuplicateTokenEx(
                source,
                MaximumAllowed,
                IntPtr.Zero,
                SecurityImpersonation,
                TokenPrimary,
                out medium))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Log("DUPLICATE_PRIMARY_TOKEN_OK=1");

            SetMediumIntegrity(medium);
            Log("SET_MEDIUM_INTEGRITY_OK=1");

            var startup = new StartupInfo { cb = Marshal.SizeOf<StartupInfo>() };
            var command = new StringBuilder(string.Join(" ", args.Select(Quote)));
            string applicationPath = Path.GetFullPath(args[0]);
            string? currentDirectory = Path.GetDirectoryName(applicationPath);

            if (!CreateProcessWithTokenW(
                medium,
                0,
                applicationPath,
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
            if (medium != IntPtr.Zero) CloseHandle(medium);
            if (source != IntPtr.Zero) CloseHandle(source);
            Log("LAUNCHER_FINALLY=1");
        }
    }
}
