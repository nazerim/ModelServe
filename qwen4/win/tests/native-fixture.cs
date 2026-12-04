// qwen4/win/tests/native-fixture.cs - TEST-ONLY scratch executable.
// Compiled by run-tests.ps1 into a TEMP fixture root as llama\llama-server.exe so the
// real launch chain (start -> serve -> Q4Launch -> native) can be exercised end to end
// WITHOUT the real server, GPUs, or model files. It emulates only the probe surfaces
// serve/check use, then serves a canned /health over a raw TcpListener (no HTTP.sys
// ACL needed). Behaviour knobs come from the ENVIRONMENT (never argv, so the argv
// contract stays exactly what serve.ps1 assembled):
//   Q4_FIXTURE_ARGV_FILE       write every received argv element, one per line
//   Q4_FIXTURE_LISTEN_DELAY_MS sleep before binding (tests the published-but-not-ready window)
//   Q4_FIXTURE_EXIT_AFTER_MS   exit by itself after N ms (early-exit / failure paths)
//   Q4_FIXTURE_EXIT_CODE       exit code for the above (default 3)
//   Q4_FIXTURE_FAIL_ALLOC      print an allocation-failure line to stderr and exit 1
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

static class NativeFixture {
    static int Main(string[] args) {
        string joined = string.Join(" ", args);
        if (joined.Contains("--version")) { Console.WriteLine("version 12973 (qwen4 test fixture - NOT a real server)"); return 0; }
        if (joined.Contains("--help")) {
            Console.WriteLine("----- common params -----");
            Console.WriteLine("  -c, --ctx-size N            context size");
            Console.WriteLine("  -m, --model FNAME           model path");
            Console.WriteLine("  -ngl, --gpu-layers N        offload layers");
            Console.WriteLine("  -np, --parallel N           slots");
            Console.WriteLine("  --load-mode MODE            mmap|none");
            Console.WriteLine("  --spec-type TYPE            none|draft");
            Console.WriteLine("  --cache-ram N               RAM cache MiB");
            Console.WriteLine("  --moe-cache-mib N           expert cache MiB");
            Console.WriteLine("  --jinja                     use jinja template");
            Console.WriteLine("  --alias NAME                model alias");
            Console.WriteLine("  --host HOST  --port PORT    bind");
            Console.WriteLine("  --tensor-split S  -ot T  -b N  -ub N  -ctk T  -ctv T");
            return 0;
        }
        if (joined.Contains("--list-devices")) {
            Console.WriteLine("Available devices:");
            Console.WriteLine("  CUDA0: NVIDIA GeForce RTX 5070 Ti (16303 MiB, 15800 MiB free)");
            Console.WriteLine("  CUDA1: NVIDIA GeForce RTX 3080 (20480 MiB, 20000 MiB free)");
            return 0;
        }
        // ---- serving mode -------------------------------------------------------
        string argvFile = Environment.GetEnvironmentVariable("Q4_FIXTURE_ARGV_FILE");
        if (!string.IsNullOrEmpty(argvFile)) File.WriteAllLines(argvFile, args, new UTF8Encoding(false));
        string host = "127.0.0.1"; int port = 8001;
        for (int i = 0; i < args.Length - 1; i++) {
            if (args[i] == "--host") host = args[i + 1];
            if (args[i] == "--port") int.TryParse(args[i + 1], out port);
        }
        Console.WriteLine("fixture: serving mode on {0}:{1}", host, port);
        Console.Error.WriteLine("fixture: stderr log line (serving {0}:{1})", host, port);
        if (Environment.GetEnvironmentVariable("Q4_FIXTURE_FAIL_ALLOC") == "1") {
            Console.Error.WriteLine("ggml_backend_cuda_buffer_type_alloc_buffer: out of memory");
            return 1;
        }
        int exitAfter = 0, exitCode = 3, listenDelay = 0;
        int.TryParse(Environment.GetEnvironmentVariable("Q4_FIXTURE_EXIT_AFTER_MS"), out exitAfter);
        int.TryParse(Environment.GetEnvironmentVariable("Q4_FIXTURE_EXIT_CODE"), out exitCode);
        int.TryParse(Environment.GetEnvironmentVariable("Q4_FIXTURE_LISTEN_DELAY_MS"), out listenDelay);
        if (exitAfter > 0 && listenDelay <= 0) { Thread.Sleep(exitAfter); return exitCode; }
        if (listenDelay > 0) Thread.Sleep(listenDelay);
        var body = Encoding.UTF8.GetBytes("{\"status\":\"ok\"}");
        var listener = new TcpListener(IPAddress.Parse(host), port);
        listener.Start();
        Console.Error.WriteLine("fixture: ready (listening {0}:{1})", host, port);
        var deadline = exitAfter > 0 ? DateTime.UtcNow.AddMilliseconds(exitAfter) : DateTime.MaxValue;
        while (DateTime.UtcNow < deadline) {
            if (!listener.Pending()) { Thread.Sleep(50); continue; }
            using (var c = listener.AcceptTcpClient()) {
                c.ReceiveTimeout = 5000;
                var buf = new byte[8192]; int total = 0;
                var s = c.GetStream();
                // read until end of headers (bounded)
                while (total < buf.Length) {
                    int n = s.Read(buf, total, buf.Length - total);
                    if (n <= 0) break;
                    total += n;
                    var txt = Encoding.ASCII.GetString(buf, 0, total);
                    if (txt.Contains("\r\n\r\n")) break;
                }
                var head = Encoding.ASCII.GetBytes(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " +
                    body.Length + "\r\nConnection: close\r\n\r\n");
                s.Write(head, 0, head.Length);
                s.Write(body, 0, body.Length);
                s.Flush();
            }
        }
        listener.Stop();
        return exitCode;
    }
}