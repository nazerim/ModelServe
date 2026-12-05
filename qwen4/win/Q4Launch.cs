// qwen4/win/Q4Launch.cs - minimal native-launch helper for the ISOLATED Qwen4 deployment.
//
// Two modes: LAUNCH (one spec-path argument) and STOP (verb 'stop', see STOP MODE below -
// a SEPARATE short-lived sender process delivering CTRL_BREAK so the qdc disk prompt
// cache can run its shutdown save). Launch mode is NOT a copy of production
// win/Launcher.cs; its jobs are:
//
//   1. Create the server process SUSPENDED, assigned to a kill-on-close Job Object
//      ATOMICALLY AT CREATION (STARTUPINFOEX + PROC_THREAD_ATTRIBUTE_JOB_LIST,
//      Windows 10+/Server 2016+). The child is in the job from the instant it exists -
//      there is no post-creation assignment gap in which a helper crash could orphan it.
//   2. Publish its PID + creation ticks (from the real process handle) atomically,
//      BEFORE the process runs a single instruction.
//   3. Resume only when the wrapper (serve.ps1) sets the named resume event - which it
//      does only AFTER server.state records the published identity under the shared
//      start/stop mutex. A stop can therefore never race an unrecorded native process.
//   4. Hold the job + watch the wrapper: if the wrapper dies (crash, kill, exit) before
//      the child exits, closing the job makes the KERNEL kill the child. No orphan is
//      possible even if every script above this helper is gone. If this helper itself
//      dies, its job handle closes and the kernel kills the child too (fail-closed).
//
// Usage:  Q4Launch.exe <specPath>                    (launch mode)
//         Q4Launch.exe stop <pid> <creation-ticks>   (stop sender, below)
// Spec (text, sentinel + key=value, strict):
//   # qwen4 launch spec v1
//   wrapper_pid=<int>  wrapper_ticks=<long>   identity of the serve.ps1 process
//   exe=<path>  workdir=<path>
//   out_log=<path>  err_log=<path>            child stdout/stderr (append, shared)
//   pub=<path>                                atomic publication file written by helper
//   event=<name>                              manual-reset resume event (Local\...)
//   pub_delay_ms=<int>                        OPTIONAL test seam: delay publication AFTER
//                                             event creation (serve never sets it)
//   create_delay_ms=<int>                     OPTIONAL test seam: stall right AFTER
//                                             creation (serve never sets it)
//   arg=<value>                               repeated, in order; child argv
//
// Ordering invariant: the resume event is created BEFORE the publication file is written,
// so "pub exists => event exists" - an opener that keys off pub can never race creation.
//
// STOP MODE (clean qdc shutdown; a SEPARATE sender process, never the launcher). The
// server child runs in its OWN hidden console and its OWN process group (see the
// CreateProcess flags), so one CTRL_BREAK can be scoped to exactly one recipient:
//   OpenProcess(pid) -> GetProcessTimes creation-ticks match (while the handle is held
//   the kernel cannot reuse the PID, so this anchors every later step) -> FreeConsole
//   (leave the caller's console) -> AttachConsole(pid) (the server's dedicated console)
//   -> SetConsoleCtrlHandler(NULL, TRUE) (the sender must not kill itself) ->
//   GenerateConsoleCtrlEvent(CTRL_BREAK, pid). NEVER group 0 and never a shared console.
//   The event is sent EXACTLY ONCE: a second CTRL_BREAK makes llama-server exit
//   immediately WITHOUT the cache save. Waiting/kill-backstop are the caller's job
//   (lifecycle.ps1 waits on its own verified handle).
// Stop-mode exit codes: 0 = event posted; 3 = identity mismatch (nothing sent);
// 4 = failure (bad args, handle/console/event - nothing sent or unproven).
//
// Launch-mode exit codes: 0..N = child exit code; 2 spec error; 3 wrapper identity mismatch;
// 4 Win32 failure (child, if created, is killed via job/terminate before exit);
// 10 wrapper died before resume; 11 wrapper died after resume (child job-killed).
//
// Handle hygiene: the ONLY inheritable handles in this process are the three std
// handles handed to the child (out log, err log, NUL stdin). Job, event, wrapper and
// child handles are all non-inheritable, so bInheritHandles=TRUE cannot leak anything
// unrelated into the server. No secret ever appears in the spec or argv (the API key
// travels in the environment only).

using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

static class Q4Launch {
    const uint CREATE_SUSPENDED = 0x00000004;
    // dedicated hidden console + own process group: the stop verb's CTRL_BREAK can then
    // be scoped to EXACTLY the server (was CREATE_NO_WINDOW: no attachable console).
    const uint CREATE_NEW_CONSOLE = 0x00000010;
    const uint CREATE_NEW_PROCESS_GROUP = 0x00000200;
    const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;
    const uint INFINITE = 0xFFFFFFFF;
    const uint WAIT_OBJECT_0 = 0;
    const uint WAIT_FAILED = 0xFFFFFFFF;
    const uint SYNCHRONIZE = 0x00100000;
    const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    const uint GENERIC_WRITE = 0x40000000;
    const uint GENERIC_READ = 0x80000000;
    const uint FILE_SHARE_READ = 1, FILE_SHARE_WRITE = 2;
    const uint OPEN_ALWAYS = 4;
    const uint FILE_ATTRIBUTE_NORMAL = 0x80;
    const uint STARTF_USESTDHANDLES = 0x00000100;
    const uint STARTF_USESHOWWINDOW = 0x00000004;
    const uint CTRL_BREAK_EVENT = 1;
    const uint FILE_END = 2;
    // FILETIME counts 100ns steps from 1601-01-01; DateTime.Ticks from 0001-01-01.
    // Adding this offset makes GetProcessTimes output equal .NET StartTime.ToUniversalTime().Ticks.
    const long FILETIME_TO_DATETIME_TICKS = 504911232000000000L;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta,
        bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta,
        bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFOEX si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attr, IntPtr val, IntPtr cb, IntPtr prev, IntPtr ret);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateJobObjectW(IntPtr sa, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int cls, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, uint len);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateEventW(IntPtr sa, bool manualReset, bool initialState, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForMultipleObjects(uint n, IntPtr[] handles, bool waitAll, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessTimes(IntPtr h, out long creation, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetExitCodeProcess(IntPtr h, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint ResumeThread(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string path, uint access, uint share, ref SECURITY_ATTRIBUTES sa,
        uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(IntPtr h, long distance, IntPtr outNew, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AttachConsole(uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);   // NULL, TRUE = ignore
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GenerateConsoleCtrlEvent(uint ctrlEvent, uint processGroupId);

    [StructLayout(LayoutKind.Sequential)]
    struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public bool bInheritHandle; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO {
        public int cb; public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute;
        public uint dwFlags; public short wShowWindow, cbReserved2; public IntPtr lpReserved2;
        public IntPtr hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public uint dwProcessId, dwThreadId; }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags; public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit; public UIntPtr Affinity; public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IO_COUNTERS { public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount, ReadTransferCount, WriteTransferCount, OtherTransferCount; }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        // COMPLETE documented layout (winnt.h, verified against Microsoft Learn
        // ns-winnt-jobobject_extended_limit_information): the three SIZE_T fields after
        // ProcessMemoryLimit are part of the struct, not an OS extension. x64 size is
        // 144 bytes (64 basic + 48 IO counters + 4*8); the kernel rejects any other
        // length with ERROR_BAD_LENGTH. No size probing - declare it exactly.
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoCounters;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    // Windows argv quoting (MSVCRT rules): backslashes are literal except before a quote.
    static string Quote(string a) {
        if (a.Length > 0 && a.IndexOfAny(new char[] { ' ', '\t', '"', '\n', '\r' }) < 0) return a;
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

    static void Fail(int code, string msg) {
        // try/catch: in stop mode the sender may have already detached its console
        // (FreeConsole) when it fails - the EXIT CODE is the contract, stderr is only
        // diagnostic and must never turn into an unhandled exception (wrong exit code).
        try { Console.Error.WriteLine("Q4Launch: " + msg); } catch { }
        Environment.Exit(code);
    }

    static IntPtr StdHandle(string path, bool forRead) {
        var sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
        sa.bInheritHandle = true;                       // the ONLY inheritable handles
        IntPtr h = CreateFileW(path, forRead ? GENERIC_READ : GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE, ref sa, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
        if (h == IntPtr.Zero || h == new IntPtr(-1))
            Fail(4, "cannot open std handle '" + path + "' win32=" + Marshal.GetLastWin32Error());
        if (!forRead && !SetFilePointerEx(h, 0, IntPtr.Zero, FILE_END))
            Fail(4, "cannot append to '" + path + "' win32=" + Marshal.GetLastWin32Error());
        return h;
    }

    // ---- STOP MODE: verify identity on a held handle, post ONE CTRL_BREAK ------------
    // See the STOP MODE header. The caller (lifecycle.ps1) re-verified PID+ticks before
    // spawning this sender, but a stale PID table is exactly what this process exists to
    // catch: OpenProcess + GetProcessTimes HERE, and the held handle anchors the send -
    // the kernel cannot reuse the PID while h is open, so AttachConsole/GCE below can
    // only ever address the verified process and its dedicated console.
    static void StopSender(string[] args) {
        uint pid = 0; long ticks = 0;
        if (args.Length != 3 || !uint.TryParse(args[1], out pid) || pid == 0 ||
            !long.TryParse(args[2], out ticks) || ticks <= 0)
            Fail(4, "usage: Q4Launch.exe stop <pid> <ticks> - bad arguments, nothing sent");
        IntPtr h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) Fail(4, "stop: cannot open pid " + pid + " win32=" + Marshal.GetLastWin32Error());
        long c, e, k, u;
        if (!GetProcessTimes(h, out c, out e, out k, out u)) {
            int err = Marshal.GetLastWin32Error();
            CloseHandle(h);
            Fail(4, "stop: GetProcessTimes(pid " + pid + ") win32=" + err);
        }
        if (c + FILETIME_TO_DATETIME_TICKS != ticks) {
            CloseHandle(h);
            Fail(3, "stop: pid " + pid + " creation time mismatch (PID reuse?) - nothing sent");
        }
        FreeConsole();                       // detach from the CALLER's console first
        if (!AttachConsole(pid)) {           // attach ONLY to the server's dedicated console
            int err = Marshal.GetLastWin32Error();
            CloseHandle(h);
            Fail(4, "stop: AttachConsole(pid " + pid + ") win32=" + err + " - no dedicated console, nothing sent");
        }
        SetConsoleCtrlHandler(IntPtr.Zero, true);            // the sender itself never receives it
        bool sent = GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid);  // its OWN group only; ONCE
        int evErr = Marshal.GetLastWin32Error();
        FreeConsole();
        CloseHandle(h);
        if (!sent) Fail(4, "stop: GenerateConsoleCtrlEvent(CTRL_BREAK," + pid + ") win32=" + evErr);
        Environment.Exit(0);                 // event posted; waiting is the caller's job
    }

    static void Main(string[] args) {
        // STOP MODE dispatch BEFORE anything else: no child is created here, so the
        // handle hygiene and spec machinery below do not apply.
        if (args.Length > 0 && args[0] == "stop") { StopSender(args); return; }
        // Handle hygiene: this process inherited its wrapper's std handles, which are
        // inheritable. Clear that flag FIRST so the CreateProcess(bInheritHandles=TRUE)
        // below can only ever pass the three handles we explicitly mark (child's logs
        // and NUL stdin) - never the wrapper's log handles or anything else.
        foreach (int n in new int[] { -10 /*STD_INPUT*/, -11 /*STD_OUTPUT*/, -12 /*STD_ERROR*/ }) {
            IntPtr h = GetStdHandle(n);
            if (h != IntPtr.Zero && h != new IntPtr(-1)) SetHandleInformation(h, 1 /*HANDLE_FLAG_INHERIT*/, 0);
        }
        if (args.Length != 1) Fail(2, "usage: Q4Launch.exe <specPath> | Q4Launch.exe stop <pid> <ticks>");
        string wrapperPidS = null, wrapperTicksS = null, exe = null, cwd = null,
               outLog = null, errLog = null, pub = null, eventName = null, pubDelayS = null, createDelayS = null;
        var argv = new System.Collections.Generic.List<string>();
        try {
            var lines = File.ReadAllLines(args[0]);
            if (lines.Length == 0 || lines[0] != "# qwen4 launch spec v1") Fail(2, "spec sentinel missing");
            var seen = new System.Collections.Generic.HashSet<string>();
            foreach (var l in lines) {
                if (l.StartsWith("#") || l.Length == 0) continue;
                int eq = l.IndexOf('=');
                if (eq <= 0) Fail(2, "spec line without key: " + l.Substring(0, Math.Min(40, l.Length)));
                string k = l.Substring(0, eq), v = l.Substring(eq + 1);
                if (k == "arg") { argv.Add(v); continue; }
                if (!seen.Add(k)) Fail(2, "duplicate spec key: " + k);
                switch (k) {
                    case "wrapper_pid": wrapperPidS = v; break;
                    case "wrapper_ticks": wrapperTicksS = v; break;
                    case "exe": exe = v; break;
                    case "workdir": cwd = v; break;
                    case "out_log": outLog = v; break;
                    case "err_log": errLog = v; break;
                    case "pub": pub = v; break;
                    case "event": eventName = v; break;
                    case "pub_delay_ms": pubDelayS = v; break;   // optional test seam
                    case "create_delay_ms": createDelayS = v; break;   // optional test seam
                    default: Fail(2, "unknown spec key: " + k); break;
                }
            }
        } catch (Exception e) { Fail(2, "spec unreadable: " + e.Message); }
        uint wrapperPid = 0; long wrapperTicks = 0;
        if (wrapperPidS == null || wrapperTicksS == null || exe == null || cwd == null ||
            outLog == null || errLog == null || pub == null || eventName == null ||
            !uint.TryParse(wrapperPidS, out wrapperPid) || !long.TryParse(wrapperTicksS, out wrapperTicks) ||
            wrapperPid == 0 || wrapperTicks <= 0)
            Fail(2, "spec incomplete or malformed");
        int pubDelayMs = 0;
        if (pubDelayS != null && (!int.TryParse(pubDelayS, out pubDelayMs) || pubDelayMs < 0))
            Fail(2, "pub_delay_ms malformed");
        int createDelayMs = 0;
        if (createDelayS != null && (!int.TryParse(createDelayS, out createDelayMs) || createDelayMs < 0))
            Fail(2, "create_delay_ms malformed");

        // ---- wrapper identity: real handle + creation time, never a PID guess ------
        IntPtr hWrapper = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, wrapperPid);
        if (hWrapper == IntPtr.Zero) Fail(3, "wrapper pid " + wrapperPid + " not openable win32=" + Marshal.GetLastWin32Error());
        long wCreate, wExit, wKernel, wUser;
        if (!GetProcessTimes(hWrapper, out wCreate, out wExit, out wKernel, out wUser))
            Fail(3, "GetProcessTimes(wrapper) win32=" + Marshal.GetLastWin32Error());
        if (wCreate + FILETIME_TO_DATETIME_TICKS != wrapperTicks) {
            CloseHandle(hWrapper);
            Fail(3, "wrapper creation time mismatch: handle=" + (wCreate + FILETIME_TO_DATETIME_TICKS) + " spec=" + wrapperTicks + " (PID reuse?)");
        }

        IntPtr hJob = IntPtr.Zero, hChild = IntPtr.Zero, hThread = IntPtr.Zero,
               hOut = IntPtr.Zero, hErr = IntPtr.Zero, hIn = IntPtr.Zero, hEvent = IntPtr.Zero;
        try {
            // ---- kill-on-close job: child can never outlive this helper ------------
            hJob = CreateJobObjectW(IntPtr.Zero, null);   // NULL SA => non-inheritable
            if (hJob == IntPtr.Zero) Fail(4, "CreateJobObject win32=" + Marshal.GetLastWin32Error());
            var jeli = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            // Exact documented struct, exact Marshal.SizeOf (144 on x64). Zero-initialized
            // memory/peak fields set no limits; kill-on-close is proven by the fixture
            // wrapper-crash tests, not assumed.
            if (!SetInformationJobObject(hJob, 9 /*JobObjectExtendedLimitInformation*/, ref jeli,
                    (uint)Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION))))
                Fail(4, "SetInformationJobObject win32=" + Marshal.GetLastWin32Error());

            hOut = StdHandle(outLog, false);
            hErr = StdHandle(errLog, false);
            hIn = StdHandle("NUL", true);

            var sb = new StringBuilder();
            sb.Append(Quote(exe));
            foreach (string a in argv) sb.Append(' ').Append(Quote(a));

            // ---- ATOMIC job assignment at creation (PROC_THREAD_ATTRIBUTE_JOB_LIST) ----
            // The child is placed in the kill-on-close job BY CreateProcess itself, so it
            // is in the job from the first instant it exists. There is NO post-creation
            // assignment window in which a helper crash could leave a suspended orphan.
            // Supported Windows 10+/Server 2016+ (documented); on anything older
            // CreateProcess fails and NO child is created (fail-closed, no racy fallback).
            IntPtr attrSize = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref attrSize);
            IntPtr attrList = Marshal.AllocHGlobal(attrSize);
            if (!InitializeProcThreadAttributeList(attrList, 1, 0, ref attrSize))
                Fail(4, "InitializeProcThreadAttributeList win32=" + Marshal.GetLastWin32Error());
            IntPtr[] jobs = new IntPtr[] { hJob };
            GCHandle gj = GCHandle.Alloc(jobs, GCHandleType.Pinned);
            // PROC_THREAD_ATTRIBUTE_JOB_LIST = ProcThreadAttributeValue(13, FALSE, TRUE, FALSE)
            //   = 13 | PROC_THREAD_ATTRIBUTE_INPUT(0x00020000) = 0x0002000D.
            // Value must persist until DeleteProcThreadAttributeList.
            if (!UpdateProcThreadAttribute(attrList, 0, new IntPtr(0x0002000D),
                    gj.AddrOfPinnedObject(), new IntPtr(IntPtr.Size), IntPtr.Zero, IntPtr.Zero))
                Fail(4, "UpdateProcThreadAttribute(JOB_LIST) win32=" + Marshal.GetLastWin32Error());

            var si = new STARTUPINFOEX();
            si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
            // dedicated console, HIDDEN (SW_HIDE): gives the stop verb an attachable
            // console owned by this process alone. std handles stay redirected below.
            si.StartupInfo.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
            si.StartupInfo.wShowWindow = 0;   // SW_HIDE
            si.StartupInfo.hStdInput = hIn; si.StartupInfo.hStdOutput = hOut; si.StartupInfo.hStdError = hErr;
            si.lpAttributeList = attrList;
            PROCESS_INFORMATION pi;
            // EXTENDED_STARTUPINFO_PRESENT(0x80000) | CREATE_SUSPENDED | CREATE_NEW_CONSOLE
            // | CREATE_NEW_PROCESS_GROUP (replaces CREATE_NO_WINDOW, which left the child
            // with no attachable console so a graceful qdc stop could not deliver
            // CTRL_BREAK; the job/identity/publication protocol is unchanged)
            bool created = CreateProcessW(exe, sb.ToString(), IntPtr.Zero, IntPtr.Zero, true,
                    0x00080000u | CREATE_SUSPENDED | CREATE_NEW_CONSOLE | CREATE_NEW_PROCESS_GROUP,
                    IntPtr.Zero, cwd, ref si, out pi);
            int createErr = Marshal.GetLastWin32Error();
            gj.Free();
            DeleteProcThreadAttributeList(attrList);
            Marshal.FreeHGlobal(attrList);
            if (!created) Fail(4, "CreateProcess(JOB_LIST) win32=" + createErr);
            hChild = pi.hProcess; hThread = pi.hThread;
            // TEST SEAM (serve.ps1 never sets this): stall immediately AFTER creation -
            // the child exists, suspended, already in the job. The boundary-crash test
            // kills the helper exactly here and verifies the kernel destroys the child.
            if (createDelayMs > 0) System.Threading.Thread.Sleep(createDelayMs);

            long cCreate, cExit, cKernel, cUser;
            if (!GetProcessTimes(hChild, out cCreate, out cExit, out cKernel, out cUser))
                Fail(4, "GetProcessTimes(child) win32=" + Marshal.GetLastWin32Error());

            // ---- resume event FIRST, publication SECOND ------------------------------
            // The opener (serve.ps1) keys off the publication file and then opens this
            // event by name. Creating the event BEFORE publishing makes "pub exists =>
            // event exists" an invariant - the opener can never race event creation.
            hEvent = CreateEventW(IntPtr.Zero, true, false, eventName);  // manual reset, non-signaled
            if (hEvent == IntPtr.Zero) Fail(4, "CreateEvent win32=" + Marshal.GetLastWin32Error());
            // TEST SEAM (serve.ps1 never sets this): intentionally delay publication AFTER
            // event creation so the opener-race test can prove the invariant under a wide,
            // deterministic window instead of a microsecond race.
            if (pubDelayMs > 0) System.Threading.Thread.Sleep(pubDelayMs);

            // ---- atomic publication BEFORE resume ----------------------------------
            string tmp = pub + ".tmp-" + Guid.NewGuid().ToString("N").Substring(0, 8);
            File.WriteAllText(tmp, "# qwen4 launch pub v1\npid=" + pi.dwProcessId +
                "\nticks=" + (cCreate + FILETIME_TO_DATETIME_TICKS) + "\nexe=" + exe + "\n", new UTF8Encoding(false));
            if (File.Exists(pub)) File.Replace(tmp, pub, null);
            else File.Move(tmp, pub);

            // ---- gate: resume only on the wrapper's event; wrapper death aborts ----
            var pre = new IntPtr[] { hWrapper, hEvent };   // wrapper FIRST: death wins ties
            uint w = WaitForMultipleObjects(2, pre, false, INFINITE);
            if (w == WAIT_FAILED) Fail(4, "WaitForMultipleObjects(pre) win32=" + Marshal.GetLastWin32Error());
            if (w == WAIT_OBJECT_0) {                      // wrapper died before resume
                CloseHandle(hJob); hJob = IntPtr.Zero;     // kernel kills the suspended child
                WaitForSingleObject(hChild, 10000);
                Fail(10, "wrapper died before resume - suspended child killed via job");
            }
            if (ResumeThread(hThread) == unchecked((uint)-1))
                Fail(4, "ResumeThread win32=" + Marshal.GetLastWin32Error());
            CloseHandle(hThread); hThread = IntPtr.Zero;

            // ---- run: child exit => exit code; wrapper death => job-kill the child --
            var post = new IntPtr[] { hChild, hWrapper };
            w = WaitForMultipleObjects(2, post, false, INFINITE);
            if (w == WAIT_FAILED) Fail(4, "WaitForMultipleObjects(post) win32=" + Marshal.GetLastWin32Error());
            if (w == WAIT_OBJECT_0) {
                uint code;
                if (!GetExitCodeProcess(hChild, out code)) Fail(4, "GetExitCodeProcess win32=" + Marshal.GetLastWin32Error());
                Environment.Exit((int)code);               // finally closes handles
            }
            CloseHandle(hJob); hJob = IntPtr.Zero;         // wrapper died: kernel kills child
            WaitForSingleObject(hChild, 10000);
            Fail(11, "wrapper died while child running - child killed via job");
        } finally {
            // Belt for any path that returns without Environment.Exit. NOTE: Fail() uses
            // Environment.Exit, which skips finally - the real fail-closed guarantee there
            // is the OS closing this process's job handle at exit, which kill-on-close
            // turns into a kernel kill of the created child. Either way: no orphan.
            if (hJob != IntPtr.Zero) CloseHandle(hJob);
            if (hThread != IntPtr.Zero) CloseHandle(hThread);
            if (hChild != IntPtr.Zero) CloseHandle(hChild);
            if (hEvent != IntPtr.Zero) CloseHandle(hEvent);
            if (hOut != IntPtr.Zero) CloseHandle(hOut);
            if (hErr != IntPtr.Zero) CloseHandle(hErr);
            if (hIn != IntPtr.Zero) CloseHandle(hIn);
            CloseHandle(hWrapper);
        }
    }
}