using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

class Launcher {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GenerateConsoleCtrlEvent(uint dwCtrlEvent, uint dwProcessGroupId);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetConsoleCtrlHandler(ConsoleCtrlDelegate handler, bool add);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AttachConsole(uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FreeConsole();

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CreateProcess(
        string lpApplicationName,
        string lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    delegate bool ConsoleCtrlDelegate(uint ctrlType);

    const uint CTRL_BREAK_EVENT = 1;
    const uint CREATE_NEW_CONSOLE = 0x00000010;
    const uint CREATE_NEW_PROCESS_GROUP = 0x00000200;
    const uint INFINITE = 0xFFFFFFFF;

    static uint serverPid = 0;
    static PROCESS_INFORMATION serverPi;

    // Windows argv quoting: backslashes count only before a quote.
    static string Quote(string a) {
        if (a.Length > 0 && a.IndexOfAny(new char[] { ' ', '\t', '"', ':', '\\', '/' }) < 0) return a;
        var sb = new StringBuilder("\"");
        int slashes = 0;
        foreach (char c in a) {
            if (c == '\\') { slashes++; continue; }
            if (c == '"') sb.Append('\\', slashes * 2 + 1);
            else sb.Append('\\', slashes);
            sb.Append(c);
            slashes = 0;
        }
        sb.Append('\\', slashes * 2).Append('"');
        return sb.ToString();
    }

    static void Main(string[] args) {
        if (args.Length < 2) {
            Console.Error.WriteLine("Usage: Launcher.exe <launch|stop> <pid|exe> [args...]");
            Environment.Exit(1);
        }

        string command = args[0];
        if (command == "launch") {
            string exe = args[1];
            string[] exeArgs = new string[args.Length - 2];
            Array.Copy(args, 2, exeArgs, 0, exeArgs.Length);

            var sb = new StringBuilder();
            sb.Append(Quote(exe));
            foreach (string a in exeArgs) sb.Append(' ').Append(Quote(a));

            var si = new STARTUPINFO();
            si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
            var pi = new PROCESS_INFORMATION();

            bool ok = CreateProcess(null, sb.ToString(), IntPtr.Zero, IntPtr.Zero, false,
                CREATE_NEW_CONSOLE | CREATE_NEW_PROCESS_GROUP, IntPtr.Zero, null, ref si, out pi);

            if (!ok) {
                int err = Marshal.GetLastWin32Error();
                Console.Error.WriteLine("CreateProcess failed: " + err);
                Environment.Exit(1);
            }

            serverPid = pi.dwProcessId;
            serverPi = pi;

            Console.WriteLine(serverPid);
            Console.Out.Flush();

            // Wait for the server to exit, then return its exit code. Stop mode signals it from outside.
            WaitForSingleObject(pi.hProcess, INFINITE);
            uint exitCode;
            GetExitCodeProcess(pi.hProcess, out exitCode);
            CloseHandle(pi.hProcess);
            CloseHandle(pi.hThread);
            Environment.Exit((int)exitCode);
        }
        else if (command == "stop") {
            uint targetPid = uint.Parse(args[1]);
            // Attach to the server's console first, then send CTRL_BREAK to its process group
            if (!FreeConsole()) {
                Console.Error.WriteLine("FreeConsole failed: " + Marshal.GetLastWin32Error());
            }
            if (!AttachConsole(targetPid)) {
                Console.Error.WriteLine("AttachConsole failed: " + Marshal.GetLastWin32Error());
                Environment.Exit(1);
            }
            // Don't let this process receive the CTRL_BREAK
            SetConsoleCtrlHandler(null, true);
            if (!GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, targetPid)) {
                int err = Marshal.GetLastWin32Error();
                Console.Error.WriteLine("GenerateConsoleCtrlEvent failed: " + err);
                FreeConsole();
                Environment.Exit(1);
            }
            FreeConsole();
            Environment.Exit(0);
        }
        else {
            Console.Error.WriteLine("Unknown command: " + command);
            Environment.Exit(1);
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr hObject);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    struct STARTUPINFO {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize;
        public int dwXCountChars, dwYCountChars;
        public int dwFillAttribute;
        public uint dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION {
        public IntPtr hProcess;
        public IntPtr hThread;
        public uint dwProcessId;
        public uint dwThreadId;
    }
}