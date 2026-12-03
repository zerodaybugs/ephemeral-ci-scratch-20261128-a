using Microsoft.Diagnostics.NETCore.Client;

internal static class Program
{
    private static int Main(string[] args)
    {
        if (args.Length != 6) return 2;
        int pid = int.Parse(args[0]);
        string profilerPath = Path.GetFullPath(args[1]);
        string protectedTarget = Path.GetFullPath(args[2]);
        string logPath = Path.GetFullPath(args[3]);
        string phase = args[4];
        string nonce = args[5];

        void Log(string text)
        {
            File.AppendAllText(logPath, $"{DateTimeOffset.UtcNow:O} {text}\n");
        }

        string status = File.ReadAllText("/proc/self/status");
        string capEff = status.Split('\n').FirstOrDefault(line => line.StartsWith("CapEff:", StringComparison.Ordinal)) ?? "CapEff: unavailable";
        Log($"phase={phase} pid={Environment.ProcessId} uid={getuid()} euid={geteuid()} {capEff}");

        try
        {
            File.WriteAllText(protectedTarget, "unexpected-direct-write");
            Log("DIRECT_PROTECTED_WRITE_UNEXPECTED=1");
            return 41;
        }
        catch (UnauthorizedAccessException)
        {
            Log("DIRECT_PROTECTED_WRITE_DENIED=1");
        }

        try
        {
            Log("ATTACH_CALL_BEGIN=1");
            Environment.SetEnvironmentVariable("ZDB_NONCE", nonce);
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

    [System.Runtime.InteropServices.DllImport("libc")]
    private static extern uint getuid();

    [System.Runtime.InteropServices.DllImport("libc")]
    private static extern uint geteuid();
}
