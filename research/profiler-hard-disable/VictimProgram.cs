using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

internal static class Program
{
    private static async Task<int> Main()
    {
        string markerDir = Environment.GetEnvironmentVariable("ZDB_PROFILER_MARKER_DIR")
            ?? throw new InvalidOperationException("missing marker dir");

        SetHighIntegrityLabel(markerDir);

        string identity = $"pid={Environment.ProcessId}\r\nuser={Environment.UserDomainName}\\{Environment.UserName}\r\nintegrityRid={IntegrityRid()}\r\n";
        File.WriteAllText(Path.Combine(markerDir, "victim-identity.txt"), identity);
        Console.WriteLine("READY " + identity.Replace("\r\n", " "));
        Console.Out.Flush();
        await Task.Delay(TimeSpan.FromMinutes(8));
        return 0;
    }

    private static void SetHighIntegrityLabel(string directory)
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.SystemDirectory, "icacls.exe"),
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        startInfo.ArgumentList.Add(directory);
        startInfo.ArgumentList.Add("/setintegritylevel");
        startInfo.ArgumentList.Add("(OI)(CI)H");

        using Process process = Process.Start(startInfo)
            ?? throw new InvalidOperationException("failed to start icacls");
        process.WaitForExit();
        string stdout = process.StandardOutput.ReadToEnd();
        string stderr = process.StandardError.ReadToEnd();
        if (process.ExitCode != 0)
        {
            throw new InvalidOperationException($"icacls failed: {process.ExitCode}; {stdout}; {stderr}");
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
