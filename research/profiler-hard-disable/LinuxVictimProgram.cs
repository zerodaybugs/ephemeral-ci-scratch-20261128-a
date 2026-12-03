internal static class Program
{
    private static async Task<int> Main()
    {
        string markerDir = Environment.GetEnvironmentVariable("ZDB_PROFILER_MARKER_DIR")
            ?? throw new InvalidOperationException("missing marker dir");
        string status = File.ReadAllText("/proc/self/status");
        string capEff = status.Split('\n').FirstOrDefault(line => line.StartsWith("CapEff:", StringComparison.Ordinal)) ?? "CapEff: unavailable";
        string identity = $"pid={Environment.ProcessId}\nuid={GetUid()}\neuid={GetEuid()}\n{capEff}\n";
        File.WriteAllText(Path.Combine(markerDir, "victim-identity.txt"), identity);
        Console.WriteLine("READY " + identity.Replace('\n', ' '));
        Console.Out.Flush();
        await Task.Delay(TimeSpan.FromMinutes(8));
        return 0;
    }

    [System.Runtime.InteropServices.DllImport("libc")]
    private static extern uint getuid();

    [System.Runtime.InteropServices.DllImport("libc")]
    private static extern uint geteuid();

    private static uint GetUid() => getuid();
    private static uint GetEuid() => geteuid();
}
