using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Diagnostics.NETCore.Client;

internal static class Program
{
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

        Log($"phase={phase} pid={Environment.ProcessId} user={Environment.UserDomainName}\\{Environment.UserName} integrityRid={IntegrityRid()}");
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
        internal const int TokenIntegrityLevel = 25;
        internal const uint TokenQuery = 0x0008;

        [DllImport("kernel32.dll")]
        internal static extern IntPtr GetCurrentProcess();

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
        internal static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

        [DllImport("advapi32.dll", SetLastError = true)]
        internal static extern IntPtr GetSidSubAuthority(IntPtr sid, uint subAuthority);

        [DllImport("kernel32.dll")]
        internal static extern bool CloseHandle(IntPtr handle);
    }
}
