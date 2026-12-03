using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Principal;
using Microsoft.Diagnostics.NETCore.Client;

[SupportedOSPlatform("windows")]
internal static class Program
{
    private const uint ProcessCreateThread = 0x0002;
    private const uint ProcessVmOperation = 0x0008;
    private const uint ProcessVmWrite = 0x0020;

    private static int Main(string[] args)
    {
        if (args.Length != 5) return 2;
        int pid = int.Parse(args[0]);
        string profilerPath = Path.GetFullPath(args[1]);
        string protectedDir = Path.GetFullPath(args[2]);
        string logPath = Path.GetFullPath(args[3]);
        string phase = args[4];

        void Log(string text)
        {
            File.AppendAllText(logPath, $"{DateTimeOffset.UtcNow:O} {text}\r\n");
        }

        uint integrity = IntegrityRid();
        int elevationType = TokenInt32(Native.TokenElevationType);
        bool elevated = TokenInt32(Native.TokenElevation) != 0;
        bool restricted = TokenIsRestricted();
        bool adminEnabled = new WindowsPrincipal(WindowsIdentity.GetCurrent())
            .IsInRole(WindowsBuiltInRole.Administrator);

        Log($"phase={phase} pid={Environment.ProcessId} user={Environment.UserDomainName}\\{Environment.UserName} integrityRid={integrity} elevationType={elevationType} elevated={(elevated ? 1 : 0)} restricted={(restricted ? 1 : 0)} adminEnabled={(adminEnabled ? 1 : 0)}");

        if (integrity != 8192 || elevated || !restricted || adminEnabled)
        {
            Log("MEDIUM_LUA_TOKEN_INVALID=1");
            return 40;
        }
        Log("MEDIUM_LUA_TOKEN_CONFIRMED=1");

        try
        {
            File.WriteAllText(Path.Combine(protectedDir, "medium-direct-write.txt"), "unexpected");
            Log("MEDIUM_DIRECT_WRITE_UNEXPECTED=1");
            return 41;
        }
        catch (UnauthorizedAccessException)
        {
            Log("MEDIUM_DIRECT_WRITE_DENIED=1");
        }

        IntPtr directProcess = Native.OpenProcess(
            ProcessCreateThread | ProcessVmOperation | ProcessVmWrite,
            false,
            unchecked((uint)pid));
        if (directProcess != IntPtr.Zero)
        {
            Native.CloseHandle(directProcess);
            Log("MEDIUM_DIRECT_PROCESS_INJECTION_OPEN_UNEXPECTED=1");
            return 43;
        }
        Log($"MEDIUM_DIRECT_PROCESS_INJECTION_OPEN_DENIED=1 error={Marshal.GetLastWin32Error()}");

        bool published = DiagnosticsClient.GetPublishedProcesses().Contains(pid);
        Log($"DIAGNOSTICS_IPC_PUBLISHED_PROCESS_VISIBLE={(published ? 1 : 0)}");

        try
        {
            Log("ATTACH_CALL_BEGIN=1");
            var client = new DiagnosticsClient(pid);
            client.AttachProfiler(
                TimeSpan.FromSeconds(15),
                Guid.Parse("6f61f373-7183-4f87-a2f5-23ee138e7d71"),
                profilerPath);
            Log("ATTACH_CALL_RETURNED=1");
            return 0;
        }
        catch (Exception ex)
        {
            Log($"ATTACH_EXCEPTION={ex.GetType().FullName}:{ex.Message}");
            return 42;
        }
        finally
        {
            Log("CLIENT_FINALLY=1");
        }
    }

    private static bool TokenIsRestricted()
    {
        if (!Native.OpenProcessToken(Native.GetCurrentProcess(), Native.TokenQuery, out IntPtr token))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            return Native.IsTokenRestricted(token);
        }
        finally
        {
            Native.CloseHandle(token);
        }
    }

    private static int TokenInt32(int informationClass)
    {
        if (!Native.OpenProcessToken(Native.GetCurrentProcess(), Native.TokenQuery, out IntPtr token))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            int size = sizeof(int);
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                if (!Native.GetTokenInformation(token, informationClass, buffer, size, out _))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                return Marshal.ReadInt32(buffer);
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }
        finally
        {
            Native.CloseHandle(token);
        }
    }

    private static uint IntegrityRid()
    {
        if (!Native.OpenProcessToken(Native.GetCurrentProcess(), Native.TokenQuery, out IntPtr token))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            Native.GetTokenInformation(token, Native.TokenIntegrityLevel, IntPtr.Zero, 0, out int needed);
            IntPtr buffer = Marshal.AllocHGlobal(needed);
            try
            {
                if (!Native.GetTokenInformation(token, Native.TokenIntegrityLevel, buffer, needed, out _))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                IntPtr sid = Marshal.ReadIntPtr(buffer);
                byte count = Marshal.ReadByte(Native.GetSidSubAuthorityCount(sid));
                return unchecked((uint)Marshal.ReadInt32(Native.GetSidSubAuthority(sid, (uint)(count - 1))));
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }
        finally
        {
            Native.CloseHandle(token);
        }
    }

    private static class Native
    {
        internal const int TokenElevationType = 18;
        internal const int TokenElevation = 20;
        internal const int TokenIntegrityLevel = 25;
        internal const uint TokenQuery = 0x0008;

        [DllImport("kernel32.dll")]
        internal static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern IntPtr OpenProcess(uint desiredAccess, bool inheritHandle, uint processId);

        [DllImport("advapi32.dll", SetLastError = true)]
        internal static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

        [DllImport("advapi32.dll", SetLastError = true)]
        internal static extern bool GetTokenInformation(
            IntPtr token,
            int tokenInformationClass,
            IntPtr tokenInformation,
            int tokenInformationLength,
            out int returnLength);

        [DllImport("advapi32.dll", SetLastError = true)]
        internal static extern bool IsTokenRestricted(IntPtr token);

        [DllImport("advapi32.dll", SetLastError = true)]
        internal static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

        [DllImport("advapi32.dll", SetLastError = true)]
        internal static extern IntPtr GetSidSubAuthority(IntPtr sid, uint subAuthority);

        [DllImport("kernel32.dll")]
        internal static extern bool CloseHandle(IntPtr handle);
    }
}
