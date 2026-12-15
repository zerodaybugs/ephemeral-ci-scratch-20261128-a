using System.Buffers;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

internal static class Program
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
    };

    public static async Task<int> Main(string[] args)
    {
        if (!OperatingSystem.IsWindows())
        {
            return 90;
        }

        if (args.Length >= 2 && args[0] == "child")
        {
            int iteration = args.Length >= 3 && int.TryParse(args[2], out int value) ? value : -1;
            return RunChild(args[1], iteration);
        }

        if (args.Length == 0 || args[0] != "matrix")
        {
            return 91;
        }

        int bufferIterations = args.Length >= 2 && int.TryParse(args[1], out int b) ? b : 30;
        int setupIterations = args.Length >= 3 && int.TryParse(args[2], out int s) ? s : 10;
        var bufferRuns = new List<ChildResult>();
        var setupRuns = new List<ChildResult>();

        for (int i = 0; i < bufferIterations; i++)
        {
            bufferRuns.Add(await RunChildProcessAsync("bufferlist", i, TimeSpan.FromSeconds(30)));
        }

        for (int i = 0; i < setupIterations; i++)
        {
            setupRuns.Add(await RunChildProcessAsync("setupthrow", i, TimeSpan.FromSeconds(20)));
        }

        int moved = bufferRuns.Count(r => r.BufferMoved == true);
        int corrupt = bufferRuns.Count(r => r.Vulnerable == true);
        int bufferFailures = bufferRuns.Count(r => r.TimedOut || r.ExitCode != 0);
        int setupLeaks = setupRuns.Count(r => r.Vulnerable == true);
        int setupFailures = setupRuns.Count(r => r.TimedOut || r.ExitCode != 0);

        var summary = new
        {
            generatedUtc = DateTimeOffset.UtcNow,
            identity = GetIdentity(),
            requested = new { bufferIterations, setupIterations },
            decisive = new
            {
                bufferMoved = moved,
                bufferCorruption = corrupt,
                bufferCrashOrTimeout = bufferFailures,
                setupResourceLeak = setupLeaks,
                setupCrashOrTimeout = setupFailures,
                currentRuntimeAffected = corrupt > 0 || bufferFailures > 0 || setupLeaks > 0,
            },
            bufferRuns,
            setupRuns,
        };

        await File.WriteAllTextAsync("results.json", JsonSerializer.Serialize(summary, JsonOptions));
        return 0;
    }

    private static int RunChild(string mode, int iteration)
    {
        try
        {
            object result = mode switch
            {
                "bufferlist" => RunBufferListProbe(iteration),
                "setupthrow" => RunSetupThrowProbe(iteration),
                _ => throw new ArgumentOutOfRangeException(nameof(mode)),
            };

            Console.Write(JsonSerializer.Serialize(result, JsonOptions));
            return 0;
        }
        catch (Exception ex)
        {
            Console.Write(JsonSerializer.Serialize(new
            {
                mode,
                iteration,
                vulnerable = false,
                harnessError = true,
                exception = ex.ToString(),
            }, JsonOptions));
            return 92;
        }
    }

    private static object RunBufferListProbe(int iteration)
    {
        const int bufferLength = 4096;
        byte[] payload = Enumerable.Range(1, 32).Select(i => checked((byte)i)).ToArray();
        byte[] receiveBuffer = AllocateAfterGarbage(bufferLength);
        Array.Fill(receiveBuffer, (byte)0xA5);

        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start(1);
        int port = ((IPEndPoint)listener.LocalEndpoint).Port;

        Task serverTask = Task.Run(() =>
        {
            using Socket accepted = listener.AcceptSocket();
            accepted.ReceiveTimeout = 10_000;
            accepted.SendTimeout = 10_000;
            byte[] incoming = new byte[payload.Length];
            int read = 0;
            while (read < incoming.Length)
            {
                int count = accepted.Receive(incoming, read, incoming.Length - read, SocketFlags.None);
                if (count == 0)
                {
                    throw new IOException("Peer closed early.");
                }
                read += count;
            }

            int written = 0;
            while (written < incoming.Length)
            {
                written += accepted.Send(incoming, written, incoming.Length - written, SocketFlags.None);
            }
        });

        try
        {
            using var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp)
            {
                NoDelay = true,
                ReceiveTimeout = 15_000,
                SendTimeout = 15_000,
            };
            socket.Connect(IPAddress.Loopback, port);

            using var eventArgs = new SocketAsyncEventArgs();
            using var completed = new ManualResetEventSlim(false);
            eventArgs.Completed += static (_, e) => ((ManualResetEventSlim)e.UserToken!).Set();
            eventArgs.UserToken = completed;
            eventArgs.BufferList = new List<ArraySegment<byte>> { new(receiveBuffer) };
            eventArgs.SendPacketsElements = new[] { new SendPacketsElement(payload) };

            long addressBefore = AddressOf(receiveBuffer);
            RunOperation(() => socket.SendPacketsAsync(eventArgs), completed, "SendPacketsAsync");
            SocketError sendError = eventArgs.SocketError;
            int sendBytes = eventArgs.BytesTransferred;

            ForceCompactingCollections(receiveBuffer);
            long addressAfter = AddressOf(receiveBuffer);
            bool moved = addressBefore != addressAfter;

            RunOperation(() => socket.ReceiveAsync(eventArgs), completed, "ReceiveAsync");
            SocketError receiveError = eventArgs.SocketError;
            int receiveBytes = eventArgs.BytesTransferred;
            serverTask.GetAwaiter().GetResult();

            bool matches = receiveBytes == payload.Length && receiveBuffer.AsSpan(0, payload.Length).SequenceEqual(payload);
            bool vulnerable = moved && receiveError == SocketError.Success && !matches;

            return new
            {
                mode = "bufferlist",
                iteration,
                vulnerable,
                bufferMoved = moved,
                addressBefore = $"0x{addressBefore:x}",
                addressAfter = $"0x{addressAfter:x}",
                sendError = sendError.ToString(),
                sendBytes,
                receiveError = receiveError.ToString(),
                receiveBytes,
                receiveBufferMatches = matches,
                receivePrefix = Convert.ToHexString(receiveBuffer.AsSpan(0, payload.Length)),
            };
        }
        finally
        {
            listener.Stop();
            GC.KeepAlive(receiveBuffer);
        }
    }

    private static object RunSetupThrowProbe(int iteration)
    {
        string directory = Path.Combine(Path.GetTempPath(), "socket-state-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        string filePath = Path.Combine(directory, "packet.bin");
        File.WriteAllBytes(filePath, new byte[] { 1, 2, 3, 4 });

        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start(1);
        int port = ((IPEndPoint)listener.LocalEndpoint).Port;
        Task<Socket> acceptTask = Task.Run(listener.AcceptSocket);

        try
        {
            using var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            socket.Connect(IPAddress.Loopback, port);
            using Socket accepted = acceptTask.GetAwaiter().GetResult();
            using var eventArgs = new SocketAsyncEventArgs();
            using var retained = new TrackingMemoryManager(3);
            using var throwing = new TrackingMemoryManager(3);
            throwing.FailFuturePins();

            eventArgs.SendPacketsElements = new[]
            {
                new SendPacketsElement(retained.Memory),
                new SendPacketsElement(throwing.Memory),
                new SendPacketsElement(filePath),
            };

            string? exception = null;
            bool unexpectedlyStarted = false;
            try
            {
                unexpectedlyStarted = socket.SendPacketsAsync(eventArgs);
            }
            catch (Exception ex)
            {
                exception = ex.GetType().FullName + ": " + ex.Message;
            }

            bool retainedPin = retained.IsRetained;
            bool exclusiveOpen;
            string? exclusiveOpenError = null;
            try
            {
                using SafeFileHandle handle = File.OpenHandle(filePath, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
                exclusiveOpen = true;
            }
            catch (Exception ex)
            {
                exclusiveOpen = false;
                exclusiveOpenError = ex.GetType().FullName + ": " + ex.Message;
            }

            return new
            {
                mode = "setupthrow",
                iteration,
                vulnerable = exception is not null && (retainedPin || !exclusiveOpen),
                retainedPin,
                exclusiveOpen,
                exclusiveOpenError,
                exception,
                unexpectedlyStarted,
            };
        }
        finally
        {
            listener.Stop();
            try { Directory.Delete(directory, recursive: true); } catch { }
        }
    }

    private static void RunOperation(Func<bool> operation, ManualResetEventSlim completed, string name)
    {
        completed.Reset();
        bool pending = operation();
        if (pending && !completed.Wait(TimeSpan.FromSeconds(15)))
        {
            throw new TimeoutException(name + " timed out.");
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static byte[] AllocateAfterGarbage(int size)
    {
        object[] garbage = new object[20_000];
        for (int i = 0; i < garbage.Length; i++)
        {
            garbage[i] = new byte[32];
        }
        byte[] result = new byte[size];
        GC.KeepAlive(garbage);
        return result;
    }

    private static void ForceCompactingCollections(byte[] liveBuffer)
    {
        for (int pass = 0; pass < 12; pass++)
        {
            object[] garbage = new object[8_000];
            for (int i = 0; i < garbage.Length; i++)
            {
                garbage[i] = new byte[64 + (i & 31)];
            }
            GC.Collect(2, GCCollectionMode.Forced, blocking: true, compacting: true);
            GC.WaitForPendingFinalizers();
            GC.KeepAlive(garbage);
            GC.KeepAlive(liveBuffer);
        }
    }

    private static long AddressOf(byte[] buffer)
    {
        GCHandle handle = GCHandle.Alloc(buffer, GCHandleType.Pinned);
        try { return handle.AddrOfPinnedObject().ToInt64(); }
        finally { handle.Free(); }
    }

    private static async Task<ChildResult> RunChildProcessAsync(string mode, int iteration, TimeSpan timeout)
    {
        string host = Environment.ProcessPath ?? throw new InvalidOperationException("Process path unavailable.");
        string assembly = Assembly.GetExecutingAssembly().Location;
        var info = new ProcessStartInfo
        {
            FileName = host,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
        };
        info.ArgumentList.Add(assembly);
        info.ArgumentList.Add("child");
        info.ArgumentList.Add(mode);
        info.ArgumentList.Add(iteration.ToString(System.Globalization.CultureInfo.InvariantCulture));
        info.Environment["DOTNET_ROLL_FORWARD"] = "Disable";
        info.Environment["DOTNET_MULTILEVEL_LOOKUP"] = "0";

        using Process process = Process.Start(info) ?? throw new InvalidOperationException("Child process failed to start.");
        Task<string> stdoutTask = process.StandardOutput.ReadToEndAsync();
        Task<string> stderrTask = process.StandardError.ReadToEndAsync();
        bool timedOut = false;
        using var cts = new CancellationTokenSource(timeout);
        try
        {
            await process.WaitForExitAsync(cts.Token);
        }
        catch (OperationCanceledException)
        {
            timedOut = true;
            try { process.Kill(entireProcessTree: true); } catch { }
            await process.WaitForExitAsync();
        }

        string stdout = await stdoutTask;
        string stderr = await stderrTask;
        bool? vulnerable = null;
        bool? moved = null;
        if (!string.IsNullOrWhiteSpace(stdout))
        {
            try
            {
                using JsonDocument document = JsonDocument.Parse(stdout);
                JsonElement root = document.RootElement;
                if (root.TryGetProperty("vulnerable", out JsonElement v) && v.ValueKind is JsonValueKind.True or JsonValueKind.False)
                {
                    vulnerable = v.GetBoolean();
                }
                if (root.TryGetProperty("bufferMoved", out JsonElement m) && m.ValueKind is JsonValueKind.True or JsonValueKind.False)
                {
                    moved = m.GetBoolean();
                }
            }
            catch (JsonException) { }
        }

        return new ChildResult(mode, iteration, timedOut, process.ExitCode, vulnerable, moved, stdout, stderr);
    }

    private static object GetIdentity()
    {
        Assembly assembly = typeof(Socket).Assembly;
        string path = assembly.Location;
        return new
        {
            framework = RuntimeInformation.FrameworkDescription,
            os = RuntimeInformation.OSDescription,
            architecture = RuntimeInformation.ProcessArchitecture.ToString(),
            environmentVersion = Environment.Version.ToString(),
            socketsAssembly = new
            {
                path,
                version = assembly.GetName().Version?.ToString(),
                informationalVersion = assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion,
                fileVersion = FileVersionInfo.GetVersionInfo(path).FileVersion,
                bytes = new FileInfo(path).Length,
                sha256 = Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(path))).ToLowerInvariant(),
            },
        };
    }

    private sealed record ChildResult(
        string Mode,
        int Iteration,
        bool TimedOut,
        int ExitCode,
        bool? Vulnerable,
        bool? BufferMoved,
        string Stdout,
        string Stderr);

    private sealed unsafe class TrackingMemoryManager : MemoryManager<byte>
    {
        private readonly byte[] _buffer;
        private readonly Stack<GCHandle> _handles = new();
        private bool _failPins;

        public TrackingMemoryManager(int length) => _buffer = new byte[length];
        public bool IsRetained => _handles.Count != 0;
        public void FailFuturePins() => _failPins = true;
        public override Span<byte> GetSpan() => _buffer;

        public override MemoryHandle Pin(int elementIndex = 0)
        {
            if (_failPins) throw new ObjectDisposedException(nameof(TrackingMemoryManager));
            if ((uint)elementIndex > (uint)_buffer.Length) throw new ArgumentOutOfRangeException(nameof(elementIndex));
            GCHandle handle = GCHandle.Alloc(_buffer, GCHandleType.Pinned);
            _handles.Push(handle);
            return new MemoryHandle((byte*)handle.AddrOfPinnedObject() + elementIndex, default, this);
        }

        public override void Unpin()
        {
            if (_handles.Count == 0) return;
            GCHandle handle = _handles.Pop();
            if (handle.IsAllocated) handle.Free();
        }

        protected override void Dispose(bool disposing)
        {
            _failPins = true;
            while (_handles.Count != 0)
            {
                GCHandle handle = _handles.Pop();
                if (handle.IsAllocated) handle.Free();
            }
        }
    }
}
