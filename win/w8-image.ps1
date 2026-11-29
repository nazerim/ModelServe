<#
  W8 re-certification for 20GB 3080 + 16GB 5070 Ti.
  Default run: exactly the two certification tests A and B.
  -FullMatrix: the cartesian product of the arrays below. A failing case skips only LARGER contexts
  of the same model/split/ot/mm/batch/ubatch/KV configuration. Exit 1 if any case fails or cleanup fails.
  -Batch/-Ubatch: default 1024/128 (ubatch <= batch, batch % ubatch == 0). -KvV q8_0|q4_0 overrides the
  V cache type of cases A/B for this run (default: A q8_0, B q4_0). -Only A|B runs one default case.
  Example: w8-recert.ps1 -Only B -KvV q8_0 -Batch 1024 -Ubatch 128 -MinFreeMiB 1024 -BootTimeoutSec 900

  Ownership: each boot runs in its own Job Object. The wrapper is created suspended, assigned to the
  job, then resumed, so nothing it starts can escape the job. Only job members are ever signalled or
  killed. No process is adopted by PID.
#>

param(
    [string[]]$Models = @('Qwen3.8-27B-UD-Q4_K_XL.gguf', 'Qwen3.8-27B-UD-Q5_K_M.gguf'),
    [string[]]$Splits = @('30,36', '28,38', '33,33', '25,41', '35,31', '47,19'),
    [int[]]$Contexts = @(32768, 65536, 98304, 131072, 163840, 196608, 229376, 262144, 294912, 327680, 393216, 458752, 524288),
    [ValidateSet('32303')][string]$Track = '32303',
    [int]$CacheMaxMiB = 65536,
    [string]$Bind = 'wsl',
    [string[]]$OvTensors = @('blk.64.*=CUDA1', 'blk.64.*=CUDA0'),
    [ValidateSet('3080', 'cuda0', 'cpu')][string[]]$MmOptions = @('3080', 'cpu'),
    [string]$KvDraft = 'q8_0',
    [int[][]]$BatchUbatch = @(@(1024,128), @(512,128), @(1024,256), @(2048,128)),
    [switch]$FullMatrix,
    [ValidateSet('A', 'B')][string]$Only,
    [int]$Batch = 1024,
    [int]$Ubatch = 128,
    [int]$MinFreeMiB = 1024,
    [int]$BootTimeoutSec = 900,
    [ValidateSet('q8_0', 'q4_0')][string]$KvV,
    [switch]$Bench,
    [ValidateSet('A-q8q8', 'A-q8q4', 'B-q8q4', 'B-q8q8')][string[]]$BenchSetups,
    [int]$Reps = 4,
    [int]$AbortFreeMiB = 400,
    [string]$BenchSplit,
    [ValidateSet('3080', 'cpu')][string]$BenchMm,
    [string]$BenchOvTensor,
    [string]$BenchCorpusDir,
    [string]$BenchBatches,
    [ValidateSet('draft-mtp', 'none')][string]$BenchSpec,
    [int]$ImageMinTokens = 1024,
    [int]$ImageMaxTokens = 1024,
    [int]$MtmdBatchMaxTokens = 1024,
    [switch]$BenchLong,
    [switch]$BenchImage,
    [string]$ImageSize = '4096x4096',
    [string[]]$LongCorpusFiles,
    [int]$LongTokens = 150000,
    [int]$LongMaxTokens = 4096,
    [int]$LongFixedOutput = 0,
    [ValidateSet('on', 'off')][string]$LongThinking = 'off'
)

. (Join-Path $PSScriptRoot 'config.ps1')

$CacheDirBase = Join-Path $script:MSRoot 'cache32303'
$LogFile = Join-Path $script:MSLogs ("w8-matrix-$(Get-Date -Format yyyyMMdd-HHmmss).csv")
$Port = $(if ($env:PORT) { [int]$env:PORT } else { 8000 })   # same default as serve.ps1

# Same resolver serve.ps1 uses, so the health URL is the address the server really binds.
$bindRes = Resolve-MSBind -Bind $Bind -Port $Port
if (-not $bindRes) { exit 1 }
$PollAddr = $bindRes.PollHost

$script:CleanupFailed = $false

# Job Object + suspended CreateProcess. Flags are CREATE_SUSPENDED | CREATE_NEW_CONSOLE only, with no
# CREATE_BREAKAWAY_FROM_JOB, so Launcher.exe and the llama-server it starts stay in the job.
function Initialize-W8Job {
    if ('W8Job' -as [type]) { return }
    $src = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public class W8LaunchResult { public uint Pid; public IntPtr Process; }

public static class W8Job {
    const uint CREATE_SUSPENDED = 0x4;
    const uint CREATE_NEW_CONSOLE = 0x10;
    const uint STARTF_USESHOWWINDOW = 0x1;
    const ushort SW_SHOWMINIMIZED = 7;
    const int JobObjectExtendedLimitInformation = 9;
    const int JobObjectBasicProcessIdList = 3;
    const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;
    const uint WAIT_TIMEOUT = 0x102;
    const int MaxMembers = 512;
    const uint SYNCHRONIZE = 0x100000;
    const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool IsProcessInJob(IntPtr proc, IntPtr job, out int result);
    [DllImport("shell32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CommandLineToArgvW(string cmd, out int argc);
    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr h);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO {
        public uint cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public uint dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public ushort wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public uint dwProcessId; public uint dwThreadId; }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit;
        public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IO_COUNTERS { public ulong a, b, c, d, e, f; }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation; public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags,
        IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObjectW(IntPtr attr, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int cls, IntPtr info, uint len);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool QueryInformationJobObject(IntPtr job, int cls, IntPtr info, uint len, IntPtr ret);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr proc);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateProcess(IntPtr proc, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetExitCodeProcess(IntPtr proc, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);

    static Win32Exception Last(string what) { return new Win32Exception(Marshal.GetLastWin32Error(), what); }

    public static IntPtr NewJob() {
        IntPtr job = CreateJobObjectW(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw Last("CreateJobObject");
        var li = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        li.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        int size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
        IntPtr p = Marshal.AllocHGlobal(size);
        try {
            Marshal.StructureToPtr(li, p, false);
            if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, p, (uint)size)) {
                var e = Last("SetInformationJobObject");
                CloseHandle(job);
                throw e;
            }
        } finally { Marshal.FreeHGlobal(p); }
        return job;
    }

    // Opens the server by PID and keeps the handle: while it is open the PID cannot be reused.
    // Membership is checked on the handle itself, so a recycled PID fails here.
    public static IntPtr OpenOwned(uint pid, IntPtr job) {
        IntPtr h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) throw Last("OpenProcess");
        int inJob;
        if (!IsProcessInJob(h, job, out inJob)) {
            var e = Last("IsProcessInJob");
            CloseHandle(h);
            throw e;
        }
        if (inJob == 0) {
            CloseHandle(h);
            throw new Exception("process " + pid + " is not a member of the job");
        }
        return h;
    }

    // Waits up to ms. Returns -1 on timeout, otherwise the exit code.
    public static long WaitExit(IntPtr proc, uint ms) {
        if (WaitForSingleObject(proc, ms) == WAIT_TIMEOUT) return -1;
        uint code;
        if (!GetExitCodeProcess(proc, out code)) throw Last("GetExitCodeProcess");
        return code;
    }

    // The live command line as the C runtime splits it (quotes and escapes honoured).
    public static string[] Argv(string cmd) {
        int n;
        IntPtr p = CommandLineToArgvW(cmd, out n);
        if (p == IntPtr.Zero) throw Last("CommandLineToArgvW");
        try {
            var a = new string[n];
            for (int i = 0; i < n; i++) a[i] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, i * IntPtr.Size));
            return a;
        } finally { LocalFree(p); }
    }

    // Fail closed: if the job assignment fails, the suspended child is terminated before it runs.
    public static W8LaunchResult Launch(string exe, string cmdLine, IntPtr job) {
        var si = new STARTUPINFO();
        si.cb = (uint)Marshal.SizeOf(typeof(STARTUPINFO));
        si.dwFlags = STARTF_USESHOWWINDOW;
        si.wShowWindow = SW_SHOWMINIMIZED;
        PROCESS_INFORMATION pi;
        var sb = new StringBuilder(cmdLine);
        if (!CreateProcessW(exe, sb, IntPtr.Zero, IntPtr.Zero, false, CREATE_SUSPENDED | CREATE_NEW_CONSOLE,
                IntPtr.Zero, null, ref si, out pi)) throw Last("CreateProcess");
        if (!AssignProcessToJobObject(job, pi.hProcess)) {
            var err = new Win32Exception(Marshal.GetLastWin32Error(), "AssignProcessToJobObject (child killed)");
            TerminateProcess(pi.hProcess, 1);
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            throw err;
        }
        if (ResumeThread(pi.hThread) == 0xFFFFFFFF) {
            var err = Last("ResumeThread");
            TerminateJobObject(job, 1);
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            throw err;
        }
        CloseHandle(pi.hThread);
        var r = new W8LaunchResult();
        r.Pid = pi.dwProcessId;
        r.Process = pi.hProcess;
        return r;
    }

    // -1 while running, otherwise the exit code.
    public static long Poll(IntPtr proc) {
        if (WaitForSingleObject(proc, 0) == WAIT_TIMEOUT) return -1;
        uint code;
        if (!GetExitCodeProcess(proc, out code)) throw Last("GetExitCodeProcess");
        return code;
    }

    public static uint[] Members(IntPtr job) {
        int size = 8 + 8 * MaxMembers;
        IntPtr buf = Marshal.AllocHGlobal(size);
        try {
            if (!QueryInformationJobObject(job, JobObjectBasicProcessIdList, buf, (uint)size, IntPtr.Zero)) throw Last("QueryInformationJobObject");
            int n = Marshal.ReadInt32(buf, 4);
            uint[] pids = new uint[n];
            for (int i = 0; i < n; i++) pids[i] = (uint)Marshal.ReadInt64(buf, 8 + 8 * i);
            return pids;
        } finally { Marshal.FreeHGlobal(buf); }
    }

    public static void Terminate(IntPtr job) {
        if (!TerminateJobObject(job, 1)) throw Last("TerminateJobObject");
    }

    public static void Close(IntPtr h) {
        if (h != IntPtr.Zero) CloseHandle(h);
    }
}
'@
    Add-Type -TypeDefinition $src -Language CSharp
}

# Windows command-line quoting (CommandLineToArgvW rules), so spaces, quotes, * and commas survive.
function ConvertTo-WinArg {
    param([string]$Arg)
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s",;()*&|<>^''=]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq '\') { $bs++; continue }
        if ($ch -eq '"') {
            [void]$sb.Append(('\' * ($bs * 2 + 1)))
            [void]$sb.Append('"')
            $bs = 0
            continue
        }
        if ($bs -gt 0) { [void]$sb.Append(('\' * $bs)); $bs = 0 }
        [void]$sb.Append($ch)
    }
    [void]$sb.Append(('\' * ($bs * 2)))
    [void]$sb.Append('"')
    return $sb.ToString()
}

# Starts powershell.exe -File <ScriptPath> <ChildArgs> suspended in $Job. Env overrides that serve.ps1
# reads as defaults are removed for the child only, so every value it gets is one passed here.
function Start-ServeChild {
    param([string]$ScriptPath, [string[]]$ChildArgs, [IntPtr]$Job)
    # serve.ps1 and config.ps1 env overrides, plus log/colour switches the server reads.
    $drop = @(
        'Q','P','TIER','MODEL','MODEL_DIR','CTX','NPRED','SPLIT','NGL','KV','KVV','KVDRAFT','OVTENSOR',
        'MM','BATCH','UBATCH','MINP','SPEC','SPECMAX','PORT','CEIL','BIND','ALIAS','BIN','CACHE_DIR',
        'CACHE_MAX','CTXCP','CMS','TRACK','MS_LOG_KEEP','NO_COLOR','LLGUIDANCE_LOG_LEVEL'
    )
    # Every LLAMA_* (LLAMA_ARG_*, LLAMA_CACHE, LLAMA_TRACE, ...) except the key serve.ps1 needs, and every GGML_*.
    $names = @([Environment]::GetEnvironmentVariables('Process').Keys | Where-Object {
        (($_ -like 'LLAMA_*') -and ($_ -ne 'LLAMA_API_KEY')) -or ($_ -like 'GGML_*') -or ($drop -contains $_)
    })
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $parts = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $ChildArgs
    $cmd = '"' + $psExe + '" ' + (($parts | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ')
    $saved = @{}
    foreach ($n in $names) {
        $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process')
        [Environment]::SetEnvironmentVariable($n, $null, 'Process')
    }
    try {
        return [W8Job]::Launch($psExe, $cmd, $Job)
    } finally {
        foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
    }
}

# Launcher.cs builds its child command line without quotes, so its binary path must not contain spaces.
function Test-LauncherExePath {
    param([string]$ExePath)
    return ($ExePath -notmatch '\s')
}

# The serving llama-server among this job's members. serve.ps1 also runs short llama-server probes
# (--help, --list-devices) inside the job, so a member counts only when its parsed command line is a
# server (-m, --port, --host and no probe flag). Unreadable or exited candidates are skipped; the caller polls.
function Get-OwnedServer {
    param([IntPtr]$Job)
    foreach ($p in [W8Job]::Members($Job)) {
        $c = Get-CimInstance Win32_Process -Filter "ProcessId=$p" -ErrorAction SilentlyContinue
        if (-not $c -or ($c.Name -ne 'llama-server.exe') -or -not $c.CommandLine) { continue }
        $t = [W8Job]::Argv($c.CommandLine)
        $isServe = ($t -contains '-m') -and ($t -contains '--port') -and ($t -contains '--host') -and
                   -not ($t -contains '--help') -and -not ($t -contains '--list-devices')
        if ($isServe) { return [uint32]$p }
    }
    return [uint32]0
}

# Listener PIDs on the port. Retries briefly on an empty or failed query (the table can lag a new bind);
# returns an empty array if it stays empty, and the caller fails closed.
function Get-ListenerPids {
    param([int]$Port)
    for ($t = 0; $t -lt 5; $t++) {
        try {
            $pids = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop | ForEach-Object { [uint32]$_.OwningProcess })
        } catch { $pids = @() }
        if ($pids.Count) { return $pids }
        Start-Sleep -Seconds 1
    }
    return @()
}

# Returns a reason when the port is taken or another llama-server is running (it could be confused with ours).
function Get-PortBusy {
    param([string]$Addr)
    $l = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
    if ($l.Count) { return ('port {0} is already listening (pid {1})' -f $Port, $l[0].OwningProcess) }
    if (Get-MSHealth -Host_ $Addr -Port $Port) { return ('{0}:{1} already answers' -f $Addr, $Port) }
    $run = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)
    if ($run.Count) { return ('{0} llama-server process(es) already running' -f $run.Count) }
    return ''
}

# Bare names live in the models dir; serve.ps1 -Model takes a full path.
function Resolve-ModelArg {
    param([string]$Model)
    if ([System.IO.Path]::GetFileName($Model) -eq $Model) { return (Join-Path $script:MSModels $Model) }
    return $Model
}

function Get-CaseCacheDir {
    param($Tc)
    $ModelBase = [System.IO.Path]::GetFileNameWithoutExtension($Tc.Model)
    $leaf = "$ModelBase-ctx$($Tc.Ctx)-split$($Tc.Split -replace ',','x')-b$($Tc.Batch)-u$($Tc.Ubatch)-ot$($Tc.OvTensor -replace '[^a-zA-Z0-9]','')-k$($Tc.Kv)v$($Tc.KvV)-d$KvDraft"
    return (Join-Path $CacheDirBase $leaf)
}

# Every serve.ps1 setting this run depends on, passed explicitly. --cache-ram is not a serve.ps1
# parameter, so it goes through serve.ps1's passthrough tail. -Cms stays the profile checkpoint step.
function Get-ServeArgs {
    param($Tc, [string]$CacheDir)
    $cacheFlags = if ($CacheDir) { @('-CacheDir', $CacheDir) } else { @('-NoCacheDir') }
    return @(
        '-Track', $Track,
        '-Model', (Resolve-ModelArg $Tc.Model),
        '-Split', $Tc.Split,
        '-Ctx', "$($Tc.Ctx)",
        '-Kv', $Tc.Kv,
        '-KvV', $Tc.KvV,
        '-KvDraft', $KvDraft
    ) + $cacheFlags + @(
        '-CacheMax', "$CacheMaxMiB",
        '-Bind', $Bind,
        '-Port', "$Port",
        '-OvTensor', $Tc.OvTensor,
        '-Mm', $Tc.Mm,
        '-Batch', "$($Tc.Batch)",
        '-Ubatch', "$($Tc.Ubatch)",
        '-Tier', 'max',
        '-Ceil', '0',
        '-Npred', '32768',
        '-Ngl', '99',
        '-MinP', '0',
        '-Spec', $script:SpecMode,
        '-SpecMax', '2',
        '-ImageMinTokens', "$ImageMinTokens", '-ImageMaxTokens', "$ImageMaxTokens", '-MtmdBatchMaxTokens', "$MtmdBatchMaxTokens",
        '-Alias', 'qwen3.8-27b',
        '-Ctxcp', "$script:MSCtxcp",
        '-Cms', "$script:MSCms",
        '--cache-ram', '32768'
    )
}

# Compares the owned server's command line with the case. Returns '' on a match, else the reason.
function Test-CommandLine {
    param([string]$CmdLine, [string]$ExePath, [string]$ExpectExe, $Tc, [string]$CacheDir)
    $toks = [W8Job]::Argv($CmdLine)
    $want = @(
        @('-m', (Resolve-ModelArg $Tc.Model)),
        @('-c', "$($Tc.Ctx)"),
        @('--tensor-split', $Tc.Split),
        @('-ctk', $Tc.Kv), @('-ctv', $Tc.KvV),
        @('-ctkd', $KvDraft), @('-ctvd', $KvDraft),
        @('-b', "$($Tc.Batch)"), @('-ub', "$($Tc.Ubatch)"),
        @('-ot', $Tc.OvTensor),
        @('--cache-disk', ($CacheDir -replace '\\', '/')),
        @('--cache-disk-max-size', "$CacheMaxMiB"),
        @('--cache-ram', '32768'),
        @('-ctxcp', "$script:MSCtxcp"),
        @('-cms', "$script:MSCms")
    )
    $noDisk = (-not $CacheDir)
    if ($noDisk) { $want = @($want | Where-Object { $_[0] -notin @('--cache-disk', '--cache-disk-max-size', '-ctxcp', '-cms') }) }
    switch ($Tc.Mm) {
        '3080'  { $want += ,@('-mmdev', 'CUDA1') }
        'cuda0' { $want += ,@('-mmdev', 'CUDA0') }
        'cpu'   { $want += ,@('--no-mmproj-offload', $null) }
        default { return "unsupported mm '$($Tc.Mm)'" }
    }
    $bad = @()
    if (-not $ExePath -or ($ExePath -ine $ExpectExe)) { $bad += "binary is $ExePath, want $ExpectExe" }
    if (-not $toks.Count -or ($toks[0] -ine $ExpectExe)) { $bad += "argv[0] is $($toks[0]), want $ExpectExe" }
    $want += ,@('--image-min-tokens', "$ImageMinTokens")
    $want += ,@('--image-max-tokens', "$ImageMaxTokens")
    $want += ,@('--mtmd-batch-max-tokens', "$MtmdBatchMaxTokens")
    if ($script:SpecMode -eq 'draft-mtp') { $want += ,@('--spec-type', 'draft-mtp') }
    if ($script:SpecMode -eq 'none') {
        foreach ($f in '--spec-type', '--spec-draft-n-max') { if ($toks -contains $f) { $bad += "unexpected $f (spec none)" } }
    }
    foreach ($w in $want) {
        $i = [array]::IndexOf($toks, $w[0])
        if ($i -lt 0) { $bad += "missing $($w[0])"; continue }
        if ($null -ne $w[1]) {
            if (($i + 1) -ge $toks.Count -or $toks[$i + 1] -ne $w[1]) {
                $got = if (($i + 1) -lt $toks.Count) { $toks[$i + 1] } else { '<none>' }
                $bad += "$($w[0]) is $got, want $($w[1])"
            }
        }
    }
    if ($noDisk -and ($toks -contains '--cache-disk')) { $bad += 'unexpected --cache-disk (cache must be off)' }
    if (($Tc.Mm -eq 'cpu') -and ($toks -contains '-mmdev')) { $bad += 'cpu layout must not pass -mmdev' }
    return ($bad -join '; ')
}

function Test-EffectiveConfig {
    param([uint32]$ServerPid, $Tc, [string]$CacheDir)
    $c = Get-CimInstance Win32_Process -Filter "ProcessId=$ServerPid" -ErrorAction SilentlyContinue
    if (-not $c) { return 'owned server gone before the config check' }
    $expectExe = Join-Path $script:MSRoot 'llama-cuda32303\llama-server.exe'
    return (Test-CommandLine -CmdLine $c.CommandLine -ExePath $c.ExecutablePath -ExpectExe $expectExe -Tc $Tc -CacheDir $CacheDir)
}

function Start-Boot {
    param($Tc, [string]$CacheDir, $L)
    try {
        $r = Start-ServeChild -ScriptPath (Join-Path $PSScriptRoot 'serve.ps1') -ChildArgs (Get-ServeArgs $Tc $CacheDir) -Job $L.Job
    } catch {
        $L.Error = "launch failed: $($_.Exception.Message)"
        return
    }
    $L.Proc = $r.Process

    $deadline = (Get-Date).AddSeconds($BootTimeoutSec)
    $L.LastValid = Get-Date
    $tick = 0
    while ((-not $L.Ready) -and ((Get-Date) -lt $deadline)) {
        Start-Sleep -Seconds 1
        $tick++
        if (($tick % 60) -eq 0) { Write-Host "  booting: $tick s elapsed (limit $BootTimeoutSec s)" -ForegroundColor DarkGray }
        $bootSnap = Update-Vram $L
        if ($script:BenchMode -and ($null -ne $bootSnap) -and (($bootSnap['3080'].Free -lt $AbortFreeMiB) -or ($bootSnap['5070Ti'].Free -lt $AbortFreeMiB))) {
            $L.Bench = @{ Status = 'LOWVRAM'; Reason = "free VRAM below $AbortFreeMiB MiB during boot" }
            $L.Error = $L.Bench.Reason
            return
        }
        if ($script:BenchMode) {
            if ($null -ne $bootSnap) { $L.LastValid = Get-Date }
            elseif (((Get-Date) - $L.LastValid).TotalSeconds -gt 30) {
                $L.Bench = @{ Status = 'NOVRAM'; Reason = 'no valid VRAM reading for both GPUs during boot (30 s)' }
                $L.Error = $L.Bench.Reason
                return
            }
        }
        $code = [W8Job]::Poll($L.Proc)
        if ($code -ge 0) { $L.Error = "serve.ps1 exited (code $code) before the server was ready"; return }
        # IntPtr is never tested for truthiness: [bool][IntPtr]::Zero is True in PowerShell 5.1.
        if ($L.SrvH -eq [IntPtr]::Zero) {
            $sp = Get-OwnedServer $L.Job
            if ($sp) { $L.Srv = $sp; $L.SrvH = [W8Job]::OpenOwned($sp, $L.Job) }
        }
        if (($L.SrvH -ne [IntPtr]::Zero) -and ([W8Job]::Poll($L.SrvH) -ge 0)) { $L.Error = 'llama-server exited before ready'; return }
        if ($L.SrvH -eq [IntPtr]::Zero) { continue }
        if ($tick % 5 -ne 0) { continue }
        $ok = $false
        try {
            $h = Invoke-RestMethod -Uri ("http://{0}:{1}/health" -f $PollAddr, $Port) -TimeoutSec 5 -ErrorAction Stop
            $ok = ($h.status -eq 'ok')
        } catch { }
        if ($ok) {
            # The listener on our port must be the owned server, and no other process may listen there.
            $owners = @(Get-ListenerPids $Port)
            $foreign = @($owners | Where-Object { $_ -ne $L.Srv })
            if ($foreign.Count) {
                $names = @($foreign | ForEach-Object {
                    $c = Get-CimInstance Win32_Process -Filter "ProcessId=$_" -ErrorAction SilentlyContinue
                    "$_ ($($c.Name), parent $($c.ParentProcessId), started $($c.CreationDate), path $($c.ExecutablePath))"
                })
                $L.Error = "port $Port answered by a process outside this job (listeners: $($names -join ', '); server: $($L.Srv))"
                return
            }
            if ($owners -contains $L.Srv) { $L.Ready = $true }
            else { $L.Error = "no listener visible on port $Port (server: $($L.Srv))"; return }
        }
    }
    if (-not $L.Ready -and -not $L.Error) { $L.Error = "server not ready after ${BootTimeoutSec}s" }
}

# Cleanup of the owned job only. Returns '' only when the server was stopped cleanly (or never
# ready) and the job is empty afterwards; anything else is a cleanup failure.
# Graceful: Launcher.exe stop (CTRL_BREAK), then wait on the held server handle. A signal failure,
# a timeout, a non-zero server exit, or a forced kill of a ready server all count as failures.
function Stop-Owned {
    param($L, [int]$GraceSeconds = 300)
    $err = ''
    try {
        if ($L.Job -ne [IntPtr]::Zero) {
            $haveSrv = ($L.SrvH -ne [IntPtr]::Zero)
            if ($L.Ready -and $haveSrv) {
                # The helper is bounded (60 s), but the signal may already have been delivered, so the server
                # always gets the full graceful window. A helper timeout or non-zero exit is a cleanup failure.
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = Join-Path $PSScriptRoot 'Launcher.exe'
                $psi.Arguments = "stop $($L.Srv)"
                $psi.UseShellExecute = $false
                $lp = [System.Diagnostics.Process]::Start($psi)
                $sigErr = ''
                if (-not $lp.WaitForExit(60000)) {
                    try { $lp.Kill() } catch { }
                    $sigErr = 'Launcher stop did not exit within 60 s (signal uncertain)'
                } elseif ($lp.ExitCode -ne 0) {
                    $sigErr = "Launcher stop exit $($lp.ExitCode) (signal uncertain)"
                }
                $lp.Dispose()
                if ($sigErr) { $err = "graceful signal failed: $sigErr" }
                $code = [W8Job]::WaitExit($L.SrvH, [uint32]($GraceSeconds * 1000))
                if ($code -lt 0) { $err = if ($err) { "$err; no graceful exit within ${GraceSeconds}s" } else { "no graceful exit within ${GraceSeconds}s" } }
                elseif ($code -ne 0) { $err = if ($err) { "$err; server exit code $code" } else { "server exit code $code after graceful stop" } }
            }
            if ($L.Ready -and $haveSrv -and ([W8Job]::Poll($L.SrvH) -lt 0)) {
                $err = if ($err) { "$err; forced termination" } else { 'forced termination of a ready server' }
            }
            # Launcher.exe and serve.ps1 wait for a pipe client that never comes, so the job is terminated.
            if (@([W8Job]::Members($L.Job)).Count) { [W8Job]::Terminate($L.Job) }
            $deadline = (Get-Date).AddSeconds(15)
            while ((@([W8Job]::Members($L.Job)).Count -gt 0) -and ((Get-Date) -lt $deadline)) { Start-Sleep -Seconds 1 }
            $left = @([W8Job]::Members($L.Job))
            if ($left.Count) { $err = "job not empty after cleanup: pids $($left -join ',')" }
        }
    } catch {
        $err = "cleanup error: $($_.Exception.Message)"
    } finally {
        [W8Job]::Close($L.SrvH); $L.SrvH = [IntPtr]::Zero
        [W8Job]::Close($L.Proc); $L.Proc = [IntPtr]::Zero
        [W8Job]::Close($L.Job); $L.Job = [IntPtr]::Zero
    }
    return $err
}

# nvidia-smi per card (matched by name). Null on any failure: VRAM columns stay blank, nothing fails.
$script:NvSmi = 'nvidia-smi.exe'
$script:VramWarned = $false
$script:VramOff = $false
$script:SpecMode = 'draft-mtp'
$script:LongMode = $false
$script:ImageMode = $false
$script:BenchMode = $false
# nvidia-smi with a 10 s limit. Output is read asynchronously (no pipe deadlock). A timed-out call is
# killed and its sample skipped; sampling is disabled only after 3 consecutive timeouts. Never throws.
$script:VramTimeouts = 0
function Get-VramSnapshot {
    if ($script:VramOff) { return $null }
    $p = $null
    $timedOut = $false
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:NvSmi
        $psi.Arguments = '--query-gpu=name,memory.used,memory.free --format=csv,noheader,nounits'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(10000)) {
            try { $p.Kill() } catch { }
            $timedOut = $true
        } elseif (-not $outTask.Wait(2000)) {
            # Bounded: a child that inherited stdout can hold the pipe open after nvidia-smi exits.
            $timedOut = $true
        }
        if ($timedOut) {
            $script:VramTimeouts++
            Write-Host "warning: nvidia-smi timed out ($($script:VramTimeouts)/3 in a row); this VRAM sample is skipped" -ForegroundColor Yellow
            if ($script:VramTimeouts -ge 3) {
                $script:VramOff = $true
                Write-Host 'warning: 3 consecutive nvidia-smi timeouts; VRAM sampling disabled for this run' -ForegroundColor Yellow
            }
            return $null
        }
        if ($p.ExitCode -ne 0) { throw "nvidia-smi exit $($p.ExitCode)" }
        $script:VramTimeouts = 0
        $snap = @{}
        foreach ($ln in @($outTask.Result -split '\r?\n')) {
            $f = @($ln -split ',' | ForEach-Object { $_.Trim() })
            if ($f.Count -ne 3) { continue }
            $card = if ($f[0] -like '*3080*') { '3080' } elseif ($f[0] -like '*5070 Ti*') { '5070Ti' } else { $null }
            if ($card) { $snap[$card] = @{ Used = [int]$f[1]; Free = [int]$f[2] } }
        }
        if ($snap.Count -ne 2) { throw 'expected one RTX 3080 and one RTX 5070 Ti' }
        return $snap
    } catch {
        if (-not $script:VramWarned) {
            Write-Host "warning: VRAM query failed ($($_.Exception.Message)); VRAM columns left blank" -ForegroundColor Yellow
            $script:VramWarned = $true
        }
        return $null
    } finally {
        if ($p) { $p.Dispose() }
    }
}

# Records min free and peak used per card, and the free value at a named stage ('' = boot sample only).
function Update-Vram {
    param($L, [string]$Stage = '')
    try {
    $snap = Get-VramSnapshot
    if (-not $snap) { return $null }
    $L.VramN++
    $V = $L.Vram
    foreach ($c in '3080', '5070Ti') {
        if ($Stage) { $V["$c.$Stage"] = $snap[$c].Free }
        if ($Stage -in @('request', 'during the request', 'after', 'during tokenization', 'prompt', 'final')) { continue }
        if (-not $V.ContainsKey("$c.minfree") -or ($snap[$c].Free -lt $V["$c.minfree"])) { $V["$c.minfree"] = $snap[$c].Free }
        if (-not $V.ContainsKey("$c.peakused") -or ($snap[$c].Used -gt $V["$c.peakused"])) { $V["$c.peakused"] = $snap[$c].Used }
    }
    return $snap
    } catch { return $null }   # sampling never ends a case
}

# Server log path: serve.ps1 adds --log-file, so it is read back from the live command line.
function Get-ServerLogPath {
    param([uint32]$ServerPid)
    if (-not $ServerPid) { return '' }
    $c = Get-CimInstance Win32_Process -Filter "ProcessId=$ServerPid" -ErrorAction SilentlyContinue
    if (-not $c -or -not $c.CommandLine) { return '' }
    $t = [W8Job]::Argv($c.CommandLine)
    $i = [array]::IndexOf($t, '--log-file')
    if (($i -ge 0) -and (($i + 1) -lt $t.Count)) { return $t[$i + 1] }
    return ''
}

function Invoke-PromptStage {
    param($L)
    if ($L.BenchPrompt) { return (& $L.BenchPrompt $L) }
    $ok = Test-Prompt $PollAddr
    $null = Update-Vram $L 'prompt'
    return $ok
}

function Test-Prompt {
    param([string]$Addr)
    $apiKey = Resolve-MSApiKey
    if (-not $apiKey) { Write-Host "  No API key found" -ForegroundColor Red; return $false }
    try {
        $r = Invoke-RestMethod -Uri ("http://{0}:{1}/v1/completions" -f $Addr, $Port) -TimeoutSec 600 -Method Post -Headers @{Authorization="Bearer $($apiKey.Value)"} -ContentType 'application/json' -Body '{"model":"qwen3.8-27b","prompt":"The capital of France is","max_tokens":10,"temperature":0}' -ErrorAction Stop
        $t = $r.timings
        Write-Host ("  PROMPT OK: cache_n={0} prompt_n={1} prompt_ms={2:N1} pred_ms={3:N1} tok/s={4:N1}/{5:N1}" -f $t.cache_n, $t.prompt_n, $t.prompt_ms, $t.predicted_ms, $t.prompt_per_second, $t.predicted_per_second) -ForegroundColor Green
        return $true
    } catch {
        Write-Host "  PROMPT FAIL: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

function Test-Config {
    param($Tc, [string]$CacheDir, [scriptblock]$Prompt)
    Write-Host ("`n=== {0} @ {1} ctx | split {2} | b{3}/u{4} | ot {5} | mm {6} | K {7} V {8} ===" -f $Tc.Model, $Tc.Ctx, $Tc.Split, $Tc.Batch, $Tc.Ubatch, $Tc.OvTensor, $Tc.Mm, $Tc.Kv, $Tc.KvV) -ForegroundColor Cyan

    $res = [pscustomobject]@{ Passed = $false; Status = ''; ServerPid = ''; Reason = ''; CleanupOk = $true; Vram = @{}; VramN = 0; LogFile = ''; LowMargin = ''; BootSeconds = ''; Bench = $null; ReqMin = @{} }
    $L = [pscustomobject]@{ Stage = ''; Job = [IntPtr]::Zero; Proc = [IntPtr]::Zero; Srv = [uint32]0; SrvH = [IntPtr]::Zero; Ready = $false; Error = ''; Vram = @{}; VramN = 0; T0 = $null; BenchPrompt = $Prompt; Bench = $null; ReqMin = @{}; ReqN = 0; LastValid = $null }
    try {
        $busy = Get-PortBusy $PollAddr
        if ($busy) {
            $res.Status = 'BUSY'
            $res.Reason = $busy
            Write-Host "  PRE-LAUNCH FAIL: $busy" -ForegroundColor Red
        } else {
            if ($CacheDir -and -not (Test-Path $CacheDir)) { New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null }
            $L.Job = [W8Job]::NewJob()
            $null = Update-Vram $L 'base'
            $L.T0 = Get-Date
            Start-Boot $Tc $CacheDir $L
            if (-not $L.Ready) {
                $res.Status = if ($L.Bench) { $L.Bench.Status } else { 'BOOT FAIL' }
                $res.BootSeconds = [int]((Get-Date) - $L.T0).TotalSeconds
                $res.Reason = $L.Error
                Write-Host "  BOOT FAIL: $($L.Error)" -ForegroundColor Red
            } else {
                $res.ServerPid = $L.Srv
                $res.BootSeconds = [int]((Get-Date) - $L.T0).TotalSeconds
                $null = Update-Vram $L 'ready'
                Write-Host "  BOOT OK (PID $($L.Srv))" -ForegroundColor Green
                $cfg = Test-EffectiveConfig $L.Srv $Tc $CacheDir
                if ($cfg) {
                    $res.Status = 'CONFIG MISMATCH'
                    $res.Reason = $cfg
                    Write-Host "  CONFIG MISMATCH: $cfg" -ForegroundColor Red
                } elseif (Invoke-PromptStage $L) {
                    $res.Status = 'PASS'
                } elseif ($L.Bench) {
                    $res.Status = $L.Bench.Status
                    $res.Reason = $L.Bench.Reason
                } else {
                    $res.Status = 'PROMPT FAIL'
                    $res.Reason = 'completion request failed'
                }
            }
        }
    } catch {
        $res.Status = 'ERROR'
        $res.Reason = $_.Exception.Message
        Write-Host "  ERROR: $($_.Exception.Message)" -ForegroundColor Red
    } finally {
        # Best-effort capture, then shutdown in an inner finally that capture errors cannot skip.
        try {
            $null = Update-Vram $L 'final'
            $res.Vram = $L.Vram
            $res.VramN = $L.VramN
        $res.Bench = $L.Bench
        $res.ReqMin = $L.ReqMin
            $res.LogFile = Get-ServerLogPath $L.Srv
            if ($L.Vram.ContainsKey('3080.minfree') -or $L.Vram.ContainsKey('5070Ti.minfree')) {
                $low = @('3080', '5070Ti') | Where-Object { $L.Vram.ContainsKey("$_.minfree") -and ($L.Vram["$_.minfree"] -lt $MinFreeMiB) }
                $res.LowMargin = [bool]$low
                if ($low) { Write-Host "  warning: low VRAM margin (min free < $MinFreeMiB MiB on $($low -join ', ')); case not failed" -ForegroundColor Yellow }
                Write-Host ("  VRAM min free 3080={0} 5070Ti={1} MiB; peak used 3080={2} 5070Ti={3} MiB ({4} samples)" -f $L.Vram['3080.minfree'], $L.Vram['5070Ti.minfree'], $L.Vram['3080.peakused'], $L.Vram['5070Ti.peakused'], $L.VramN) -ForegroundColor DarkGray
            }
        } catch {
            Write-Host "  warning: final VRAM/log capture failed: $($_.Exception.Message)" -ForegroundColor Yellow
        } finally {
            $cleanErr = Stop-Owned $L
            if ($cleanErr) {
                $res.CleanupOk = $false
                $res.Status = 'CLEANUP FAILED'
                $res.Reason = $cleanErr
                $script:CleanupFailed = $true
                Write-Host "  CLEANUP FAILED: $cleanErr" -ForegroundColor Red
            }
        }
    }
    $res.Passed = ($res.Status -eq 'PASS') -and $res.CleanupOk
    return $res
}

function New-Row {
    param($Tc, $Res)
    $v = if ($Res.Vram) { $Res.Vram } else { @{} }
    function Vr([string]$k) { if ($v.ContainsKey($k)) { $v[$k] } else { '' } }
    return [pscustomobject]@{
        Model = $Tc.Model
        Split = $Tc.Split
        Ctx = $Tc.Ctx
        OvTensor = $Tc.OvTensor
        Mm = $Tc.Mm
        Batch = $Tc.Batch
        Ubatch = $Tc.Ubatch
        Kv = $Tc.Kv
        KvV = $Tc.KvV
        KvDraft = $KvDraft
        Track = $Track
        CacheMaxMiB = $CacheMaxMiB
        CacheRamMiB = 32768
        Bind = $Bind
        BindHost = $bindRes.BindHost
        Status = $Res.Status
        Passed = $Res.Passed
        ServerPid = $Res.ServerPid
        CleanupOk = $Res.CleanupOk
        Reason = $Res.Reason
        LowMargin = $Res.LowMargin
        LogFile = $Res.LogFile
        BootSeconds = $Res.BootSeconds
        VramSamples = if ($Res.VramN) { $Res.VramN } else { '' }
        Vram3080Base = Vr '3080.base'
        Vram3080Ready = Vr '3080.ready'
        Vram3080Prompt = Vr '3080.prompt'
        Vram3080MinFree = Vr '3080.minfree'
        Vram3080PeakUsed = Vr '3080.peakused'
        Vram5070TiBase = Vr '5070Ti.base'
        Vram5070TiReady = Vr '5070Ti.ready'
        Vram5070TiPrompt = Vr '5070Ti.prompt'
        Vram5070TiMinFree = Vr '5070Ti.minfree'
        Vram5070TiPeakUsed = Vr '5070Ti.peakused'
    }
}

$defaultCases = @(
    [pscustomobject]@{ Name = 'A'; Model = 'Qwen3.8-27B-UD-Q4_K_XL.gguf'; Split = '32,34'; Ctx = 262144; OvTensor = 'blk.64.*=CUDA1'; Mm = '3080'; Batch = $Batch; Ubatch = $Ubatch; Kv = 'q8_0'; KvV = $(if ($KvV) { $KvV } else { 'q8_0' }) },
    [pscustomobject]@{ Name = 'B'; Model = 'Qwen3.8-27B-UD-Q5_K_M.gguf'; Split = '32,34'; Ctx = 262144; OvTensor = 'blk.64.*=CUDA1'; Mm = '3080'; Batch = $Batch; Ubatch = $Ubatch; Kv = 'q8_0'; KvV = $(if ($KvV) { $KvV } else { 'q4_0' }) }
)

foreach ($k in 'BenchSplit', 'BenchMm', 'BenchOvTensor', 'BenchCorpusDir', 'BenchBatches', 'BenchSpec') {
    if ($PSBoundParameters.ContainsKey($k) -and -not $Bench) {
        Write-Host "refusing: -$k is a benchmark option; add -Bench" -ForegroundColor Red
        exit 2
    }
}
foreach ($k in 'LongCorpusFiles', 'LongFixedOutput', 'LongMaxTokens', 'LongTokens', 'LongThinking') {
    if ($PSBoundParameters.ContainsKey($k) -and -not $BenchLong) {
        Write-Host "refusing: -$k needs -BenchLong" -ForegroundColor Red
        exit 2
    }
}
if ($PSBoundParameters.ContainsKey('ImageSize') -and -not $BenchImage) { Write-Host 'refusing: -ImageSize needs -BenchImage' -ForegroundColor Red; exit 2 }
if ($BenchImage) {
    if (-not $BenchLong) { Write-Host 'refusing: -BenchImage needs -BenchLong (prime text files)' -ForegroundColor Red; exit 2 }
    if ((-not $BenchSetups) -or (@($BenchSetups).Count -ne 1) -or (-not $BenchBatches) -or $BenchBatches.Contains(',')) {
        Write-Host 'refusing: -BenchImage needs exactly one -BenchSetups name and one -BenchBatches pair' -ForegroundColor Red; exit 2
    }
    if ($ImageSize -notmatch '^[1-9][0-9]{2,4}x[1-9][0-9]{2,4}$') { Write-Host "refusing: -ImageSize '$ImageSize' must be WxH" -ForegroundColor Red; exit 2 }
}
if ($BenchLong -and -not $Bench) { Write-Host 'refusing: -BenchLong needs -Bench' -ForegroundColor Red; exit 2 }
if ($BenchLong) {
    $lf = @($LongCorpusFiles | Where-Object { $_ })
    if ($lf.Count -lt 1) { Write-Host 'refusing: -BenchLong needs -LongCorpusFiles (one file per rep, in order)' -ForegroundColor Red; exit 2 }
    if (@($lf | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) }).Count) {
        Write-Host 'refusing: a -LongCorpusFiles entry is not a file' -ForegroundColor Red; exit 2
    }
    if ($PSBoundParameters.ContainsKey('Reps') -and ($Reps -ne $lf.Count)) {
        Write-Host "refusing: -Reps $Reps must equal the number of -LongCorpusFiles ($($lf.Count))" -ForegroundColor Red; exit 2
    }
    if (($LongTokens -lt 2000) -or ($LongMaxTokens -lt 1) -or ($LongFixedOutput -lt 0)) {
        Write-Host 'refusing: -LongTokens >= 2000, -LongMaxTokens >= 1, -LongFixedOutput >= 0' -ForegroundColor Red; exit 2
    }
}
if ($ImageMinTokens -gt $ImageMaxTokens) {
    Write-Host 'refusing: -ImageMinTokens must not exceed -ImageMaxTokens' -ForegroundColor Red; exit 2
}
if ($BenchBatches) {
    $bad = @($BenchBatches.Split(',') | Where-Object {
        $m = [regex]::Match($_, '^([1-9][0-9]*)/([1-9][0-9]*)$')
        -not $m.Success -or ([int]$m.Groups[2].Value -gt [int]$m.Groups[1].Value) -or (([int]$m.Groups[1].Value % [int]$m.Groups[2].Value) -ne 0)
    })
    if ($bad.Count) { Write-Host "refusing: -BenchBatches '$BenchBatches': each pair is batch/ubatch with ubatch <= batch and batch % ubatch == 0" -ForegroundColor Red; exit 2 }
}
if ($Bench -and ($BenchSplit -or $BenchMm -or $BenchOvTensor) -and ((-not $BenchSetups) -or (@($BenchSetups).Count -ne 1))) {
    Write-Host 'refusing: -BenchSplit/-BenchMm/-BenchOvTensor need exactly one -BenchSetups name' -ForegroundColor Red
    exit 2
}
if ($BenchSplit) {
    $sp = [regex]::Match($BenchSplit, '^([1-9][0-9]*),([1-9][0-9]*)$')
    if (-not $sp.Success -or (([int]$sp.Groups[1].Value + [int]$sp.Groups[2].Value) -ne 66)) {
        Write-Host "refusing: -BenchSplit '$BenchSplit' must be two positive integers summing to 66" -ForegroundColor Red
        exit 2
    }
}
if ($BenchOvTensor -and ($BenchOvTensor -notmatch '^[A-Za-z0-9._*-]+=(CPU|CUDA[01])(,[A-Za-z0-9._*-]+=(CPU|CUDA[01]))*$')) {
    Write-Host "refusing: -BenchOvTensor '$BenchOvTensor' must be pattern=CPU|CUDA0|CUDA1, comma-separated" -ForegroundColor Red
    exit 2
}
if ($BenchCorpusDir -and -not (Test-Path -LiteralPath $BenchCorpusDir -PathType Container)) {
    Write-Host "refusing: -BenchCorpusDir '$BenchCorpusDir' is not a folder" -ForegroundColor Red
    exit 2
}

if ($Bench -and ($FullMatrix -or $KvV)) {
    Write-Host 'refusing: -Bench does not combine with -FullMatrix or -KvV' -ForegroundColor Red
    exit 2
}

if ($KvV -and $FullMatrix) {
    Write-Host 'refusing: -KvV applies to the default cases A/B only; do not combine it with -FullMatrix' -ForegroundColor Red
    exit 2
}

if (($Ubatch -lt 1) -or ($Ubatch -gt $Batch) -or (($Batch % $Ubatch) -ne 0)) {
    Write-Host "refusing: -Batch/-Ubatch $Batch/$Ubatch (need ubatch <= batch and batch % ubatch == 0)" -ForegroundColor Red
    exit 2
}

Initialize-W8Job

if (-not (Test-LauncherExePath (Join-Path $script:MSRoot 'llama-cuda32303\llama-server.exe'))) {
    Write-Host 'refusing: llama-server path has spaces, and Launcher.cs does not quote it' -ForegroundColor Red
    exit 2
}

# ---- benchmark (-Bench): reuses Test-Config (boot, ownership, config check, cleanup) ----
if ($Bench) {
    Add-Type -AssemblyName System.Net.Http
    $script:BenchMode = $true
    $script:BenchSetupDefs = @(
        [pscustomobject]@{ Name = 'A-q8q8'; Model = 'Qwen3.8-27B-UD-Q4_K_XL.gguf'; Split = '32,34'; V = 'q8_0'; Mm = '3080'; OvTensor = 'blk.64.*=CUDA1' },
        [pscustomobject]@{ Name = 'A-q8q4'; Model = 'Qwen3.8-27B-UD-Q4_K_XL.gguf'; Split = '32,34'; V = 'q4_0'; Mm = '3080'; OvTensor = 'blk.64.*=CUDA1' },
        [pscustomobject]@{ Name = 'B-q8q4'; Model = 'Qwen3.8-27B-UD-Q5_K_M.gguf'; Split = '32,34'; V = 'q4_0'; Mm = '3080'; OvTensor = 'blk.64.*=CUDA1' },
        [pscustomobject]@{ Name = 'B-q8q8'; Model = 'Qwen3.8-27B-UD-Q5_K_M.gguf'; Split = '31,35'; V = 'q8_0'; Mm = '3080'; OvTensor = 'blk.64.*=CUDA1' }
    )

    # Corpus: the .md and .ps1 text of this folder (no key values; checked before use).
    function Get-BenchCorpus {
        $parts = @(Get-ChildItem -LiteralPath $(if ($BenchCorpusDir) { $BenchCorpusDir } else { $PSScriptRoot }) -File | Where-Object { $_.Extension -in '.md', '.ps1' } |
            Sort-Object Name | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 })
        return ($parts -join "`n`n")
    }

    # Async POST with VRAM judged every second, under the same LOWVRAM/NOVRAM rules as the completion request.
    # Bounded by a per-call timeout ($TimeoutSec). Prompt preparation checks its budget with Assert-PrepTime.
    function Invoke-BenchPost {
        param($L, [string]$Path, [string]$Body, [string]$Where, [int]$TimeoutSec = 120)
        $client = $null; $cts = $null
        try {
            $key = Resolve-MSApiKey
            $client = New-Object System.Net.Http.HttpClient
            $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
            $client.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $key.Value)
            $content = New-Object System.Net.Http.StringContent($Body, [Text.Encoding]::UTF8, 'application/json')
            $cts = New-Object System.Threading.CancellationTokenSource
            $task = $client.PostAsync(("http://{0}:{1}{2}" -f $PollAddr, $Port, $Path), $content, $cts.Token)
            $L.LastValid = Get-Date
            $stop = ''
            while (-not $task.IsCompleted) {
                Start-Sleep -Milliseconds 1000
                if ($task.IsCompleted) { break }
                $v = Get-BenchVerdict $L $Where
                if ($v -eq 'low') { $stop = 'LOWVRAM'; break }
                if (($v -eq 'novram') -and (((Get-Date) - $L.LastValid).TotalSeconds -gt 30)) { $stop = 'NOVRAM'; break }
            }
            if ($stop) {
                $cts.Cancel()
                try { $null = $task.Wait(30000) } catch { }   # a cancelled request throws on Wait; expected
                throw "BENCHSTOP $stop $Where"
            }
            $resp = $task.Result
            $v = Get-BenchVerdict $L $Where 3
            if ($v -ne 'ok') { throw ('BENCHSTOP ' + $(if ($v -eq 'low') { 'LOWVRAM' } else { 'NOVRAM' }) + " $Where") }
            $text = $resp.Content.ReadAsStringAsync().Result
            if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode) from $Path" }
            return $text
        } finally {
            if ($client) { $client.Dispose() }
            if ($cts) { $cts.Dispose() }
        }
    }

    # Prompt preparation only: the budget is set by Get-RepPrompt / Get-LongPrompt, never by completion.
    function Assert-PrepTime {
        if ((Get-Date) -gt $script:TokDeadline) { throw 'prompt preparation exceeded its time budget' }
    }

    function Get-TokenCount {
        param($L, [string]$Text, [string]$Where)
        Assert-PrepTime
        $r = Invoke-BenchPost $L '/tokenize' (@{ content = $Text } | ConvertTo-Json -Compress) $Where | ConvertFrom-Json
        return @($r.tokens).Count
    }

    # One prompt per rep (different corpus slice and nonce), shared by every config of that rep.
    function Get-RepPrompt {
        param([int]$Rep, $L)
        if ($script:BenchPrompts.ContainsKey($Rep)) { return $script:BenchPrompts[$Rep] }
        if ($script:LongMode) { return (Get-LongPrompt $Rep $L) }
        $script:TokDeadline = (Get-Date).AddSeconds(300)
        $nonce = [guid]::NewGuid().ToString()
        $prefix = "Benchmark nonce $nonce, repetition $Rep. The text follows.`n`n"
        $suffix = "`n`nInstruction: write a long, detailed summary of the text above. Cover every section, name the main decisions, and explain each setting you find."
        $target = 30000 - (Get-TokenCount $L ($prefix + $suffix) 'during tokenization')
        $ext = $script:BenchCorpus + "`n`n" + $script:BenchCorpus
        $start = ($Rep * 45000) % $script:BenchCorpus.Length
        $body = $ext.Substring($start, [Math]::Min(4 * $target, $ext.Length - $start))
        for ($i = 0; $i -lt 6; $i++) {
            $n = Get-TokenCount $L $body 'during tokenization'
            if ([Math]::Abs($n - $target) -le 50) { break }
            if ($n -gt $target) { $body = $body.Substring(0, [int]($body.Length * $target / $n)) }
            else { $body = $body + $ext.Substring(0, [Math]::Min([int](($target - $n) * 4) + 100, $ext.Length)) }
        }
        $text = $prefix + $body + $suffix
        $total = Get-TokenCount $L $text 'during tokenization'
        if ([Math]::Abs($total - 30000) -gt 50) { throw "prompt trim failed: $total tokens" }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))) -replace '-', '').Substring(0, 16)
        $script:BenchPrompts[$Rep] = [pscustomobject]@{ Text = $text; Hash = $hash; Tokens = $total }
        return $script:BenchPrompts[$Rep]
    }

    # One verdict per sample: 'ok', 'low' (a card below -AbortFreeMiB) or 'novram' (no valid reading for both).
    # Tries > 1 re-reads on failure, so one slow nvidia-smi call does not decide a verdict.
    function Get-BenchVerdict {
        param($L, [string]$Stage, [int]$Tries = 1)
        $snap = $null
        for ($k = 0; ($k -lt $Tries) -and ($null -eq $snap); $k++) { $snap = Update-Vram $L $Stage }
        if ($null -eq $snap) { return 'novram' }
        $L.LastValid = Get-Date
        if ($L.Stage) {
            foreach ($c in '3080', '5070Ti') {
                $k = "$($L.Stage).$c"
                if (-not $L.ReqMin.ContainsKey($k) -or ($snap[$c].Free -lt $L.ReqMin[$k])) { $L.ReqMin[$k] = $snap[$c].Free }
            }
        }
        if ($Stage -in 'request', 'during the request', 'after') {
            foreach ($c in '3080', '5070Ti') {
                if (-not $L.ReqMin.ContainsKey($c) -or ($snap[$c].Free -lt $L.ReqMin[$c])) { $L.ReqMin[$c] = $snap[$c].Free }
            }
        }
        if (($snap['3080'].Free -lt $AbortFreeMiB) -or ($snap['5070Ti'].Free -lt $AbortFreeMiB)) { return 'low' }
        return 'ok'
    }

    function Set-BenchStop {
        param($L, [string]$Verdict, [string]$Where, $Bp)
        $hash = if ($Bp) { $Bp.Hash } else { '' }
        if ($Verdict -eq 'low') {
            $L.Bench = @{ Status = 'LOWVRAM'; Reason = "free VRAM below $AbortFreeMiB MiB $Where"; PromptHash = $hash }
        } else {
            $L.Bench = @{ Status = 'NOVRAM'; Reason = "no valid VRAM reading for both GPUs $Where"; PromptHash = $hash }
        }
        return $false
    }

    # Async request. VRAM is judged before tokenization, before the request, every second during it,
    # and after it completes. A PASS needs valid timings (see the checks below).
    function Invoke-BenchRequest {
        param($L, [int]$Rep)
        if ($script:ImageMode) { return (Invoke-ImageRequest $L $Rep) }
        if ($script:LongMode) { return (Invoke-LongRequest $L $Rep) }
        $client = $null; $cts = $null; $bp = $null
        try {
            $v = Get-BenchVerdict $L 'pre-tokenize' 3
            if ($v -ne 'ok') { return (Set-BenchStop $L $v 'before tokenization') }
            $bp = Get-RepPrompt $Rep $L
            $v = Get-BenchVerdict $L 'pre-request' 3
            if ($v -ne 'ok') { return (Set-BenchStop $L $v 'before the request' $bp) }
            $payload = @{ prompt = $bp.Text; n_predict = 400; temperature = 0; ignore_eos = $true; seed = 42;
                          cache_prompt = $false; stream = $false } | ConvertTo-Json -Compress
            $key = Resolve-MSApiKey
            $client = New-Object System.Net.Http.HttpClient
            $client.Timeout = [TimeSpan]::FromSeconds(1200)
            $client.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $key.Value)
            $content = New-Object System.Net.Http.StringContent($payload, [Text.Encoding]::UTF8, 'application/json')
            $cts = New-Object System.Threading.CancellationTokenSource
            $task = $client.PostAsync(("http://{0}:{1}/completion" -f $PollAddr, $Port), $content, $cts.Token)
            $L.LastValid = Get-Date
            $stop = ''
            while (-not $task.IsCompleted) {
                Start-Sleep -Milliseconds 1000
                if ($task.IsCompleted) { break }
                $v = Get-BenchVerdict $L 'request'
                if ($v -eq 'low') { $stop = 'low'; break }
                if (($v -eq 'novram') -and (((Get-Date) - $L.LastValid).TotalSeconds -gt 30)) { $stop = 'novram'; break }
            }
            if ($stop) {
                $cts.Cancel()
                try { $null = $task.Wait(30000) } catch { }   # a cancelled request throws on Wait; expected
                return (Set-BenchStop $L $stop 'during the request' $bp)
            }
            $resp = $task.Result
            $v = Get-BenchVerdict $L 'after' 3
            if ($v -ne 'ok') { return (Set-BenchStop $L $v 'after the request' $bp) }
            $text = $resp.Content.ReadAsStringAsync().Result
            if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode)" }
            $t = ($text | ConvertFrom-Json).timings
            $fails = @()
            if (-not $t) { $fails += 'no timings in response' } else {
                if ($null -eq $t.cache_n) { $fails += 'cache_n missing' } elseif ([int]$t.cache_n -ne 0) { $fails += "cache_n=$($t.cache_n) (want 0)" }
                if ($null -eq $t.predicted_n) { $fails += 'predicted_n missing' } elseif ([int]$t.predicted_n -ne 400) { $fails += "predicted_n=$($t.predicted_n) (want 400)" }
                if ($null -eq $t.prompt_n) { $fails += 'prompt_n missing' } elseif ([Math]::Abs([int]$t.prompt_n - 30000) -gt 50) { $fails += "prompt_n=$($t.prompt_n) (want 30000 +-50)" }
                if (-not ($t.prompt_per_second -gt 0)) { $fails += 'prompt_per_second not > 0' }
                if (-not ($t.predicted_per_second -gt 0)) { $fails += 'predicted_per_second not > 0' }
                if ($script:SpecMode -eq 'draft-mtp' -and $null -eq $t.draft_n) { $fails += 'draft_n missing (spec draft-mtp)' }
            }
            $L.Bench = @{
                Status = $(if ($fails.Count) { 'INVALID' } else { 'OK' }); Reason = ($fails -join '; ')
                PromptHash = $bp.Hash; PromptTokens = $bp.Tokens
                PromptN = $t.prompt_n; CacheN = $t.cache_n; PromptMs = $t.prompt_ms; PromptPerSec = $t.prompt_per_second
                PredictedN = $t.predicted_n; PredictedPerSec = $t.predicted_per_second
                DraftN = $t.draft_n; DraftAccepted = $t.draft_n_accepted
            }
            return ($fails.Count -eq 0)
        } catch {
            $msg = $_.Exception.Message
            if ($msg -match '^BENCHSTOP (LOWVRAM|NOVRAM) (.+)$') {
                return (Set-BenchStop $L $(if ($matches[1] -eq 'LOWVRAM') { 'low' } else { 'novram' }) $matches[2] $bp)
            }
            $L.Bench = @{ Status = 'REQUEST FAILED'; Reason = $msg; PromptHash = $(if ($bp) { $bp.Hash } else { '' }) }
            return $false
        } finally {
            if ($client) { $client.Dispose() }
            if ($cts) { $cts.Dispose() }
        }
    }

    # ---- long-context mode (-BenchLong): deterministic prompts from the given files, quality records ----
    function Get-Sha12 {
        param([string]$Text)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').Substring(0, 12)
    }

    function Normalize-Ans {
        param([string]$S)
        return (($S.ToLowerInvariant().Trim()) -replace '\s+', ' ').TrimEnd('.')
    }

    # Eight fictitious records, seeded by rep. Records 2 and 5 get later corrections.
    function New-LongRecords {
        param([int]$Rep)
        $rng = New-Object System.Random (7919 * $Rep + 17)
        $owners = @('alder', 'birch', 'cedar', 'dune', 'elm', 'fjord', 'grove', 'heath')
        $recs = @()
        for ($k = 1; $k -le 8; $k++) {
            $code = 'K' + (-join (1..4 | ForEach-Object { [char]$rng.Next(97, 123) }))
            $recs += [pscustomobject]@{ N = $k; Id = ('R{0:D4}' -f $rng.Next(1000, 9999)); Owner = $owners[$rng.Next(8)]
                                        Code = $code; Value = $rng.Next(100, 999); Corrected = $null }
        }
        foreach ($k in 2, 5) {
            $c = $rng.Next(100, 999)
            while ($c -eq $recs[$k - 1].Value) { $c = $rng.Next(100, 999) }
            $recs[$k - 1].Corrected = $c
        }
        return $recs
    }

    function Get-FinalValue {
        param($R)
        if ($null -ne $R.Corrected) { return "$($R.Corrected)" }
        return "$($R.Value)"
    }

    # Keys for Q1..Q8, from the inserted records (questions are in Build-LongUserText).
    # Q2, Q5 need corrections; Q6 and Q7 need the joins (3-6, 1-8).
    function Get-LongKeys {
        param($Recs)
        $keys = @()
        for ($k = 1; $k -le 5; $k++) { $keys += Get-FinalValue $Recs[$k - 1] }
        $keys += Get-FinalValue $Recs[5]
        $keys += $Recs[7].Code
        $keys += $Recs[7].Owner
        return $keys
    }

    # Places the records and joins at fixed fractions of the excerpt (5..95 %), seeded by rep.
    function Build-LongBody {
        param([string]$Excerpt, $Recs, [int]$Rep)
        $rng = New-Object System.Random (104729 * $Rep + 3)
        $fr = @(1..8 | ForEach-Object { 0.05 + 0.90 * $rng.NextDouble() } | Sort-Object)
        $ins = @()
        for ($k = 0; $k -lt 8; $k++) {
            $r = $Recs[$k]
            $ins += [pscustomobject]@{ At = $fr[$k]; Text = "[RECORD $($r.N)] id=$($r.Id) owner=$($r.Owner) code=$($r.Code) value=$($r.Value)" }
        }
        foreach ($k in 2, 5) {
            $r = $Recs[$k - 1]
            $ins += [pscustomobject]@{ At = [Math]::Min(0.97, $fr[$k - 1] + 0.15); Text = "[CORRECTION] record ${k}: value is now $($r.Corrected)" }
        }
        $ins += [pscustomobject]@{ At = 0.40; Text = '[JOIN] record 3 and record 6 share a batch' }
        $ins += [pscustomobject]@{ At = 0.80; Text = '[JOIN] record 1 and record 8 share a region' }
        $body = $Excerpt
        foreach ($i in @($ins | Sort-Object At -Descending)) {
            $body = $body.Insert([int]($body.Length * $i.At), "`n" + $i.Text + "`n")
        }
        return $body
    }

    function Build-LongUserText {
        param([string]$Body, [string]$Nonce)
        $q = @(
            '[ASK 1] final value of record 1', '[ASK 2] final value of record 2', '[ASK 3] final value of record 3',
            '[ASK 4] final value of record 4', '[ASK 5] final value of record 5',
            '[ASK 6] final value of the record that shares a batch with record 3',
            '[ASK 7] code of the record that shares a region with record 1',
            '[ASK 8] owner of record 8'
        ) -join "`n"
        return ("Run nonce: $Nonce`n`n" + $Body + "`n`nTask: answer the 8 questions first, one line each, exactly as 'Q<n>: <answer>':`n" +
                $q + "`n`nThen write a detailed, structured review and summary of the material above, and list the next steps.")
    }

    # Renders the user text with the chat template (thinking per -LongThinking), then counts its tokens.
    function Get-LongRendered {
        param($L, [string]$Text)
        Assert-PrepTime
        $body = New-ChatBody @(@{ role = 'user'; content = $Text }) @{ chat_template_kwargs = @{ enable_thinking = ($LongThinking -eq 'on') } }
        return ((Invoke-BenchPost $L '/apply-template' $body 'during tokenization' | ConvertFrom-Json).prompt)
    }

    function Get-LongPrompt {
        param([int]$Rep, $L)
        if ($script:CorpusFail) { throw $script:CorpusFail }
        $script:TokDeadline = (Get-Date).AddSeconds(900)
        $raw = Get-Content -LiteralPath $script:LongFiles[$Rep - 1] -Raw -Encoding UTF8
        $nonce = Get-Sha12 ("rep=$Rep;file=" + (Get-Sha12 $raw))
        $recs = New-LongRecords $Rep
        $keys = Get-LongKeys $recs
        $want = $LongTokens
        $len = [Math]::Min($raw.Length, [int]($want * 4))
        for ($i = 0; $i -lt 5; $i++) {
            $text = Build-LongUserText (Build-LongBody $raw.Substring(0, $len) $recs $Rep) $nonce
            $rendered = Get-LongRendered $L $text
            Assert-PrepTime
            $n = @((Invoke-BenchPost $L '/tokenize' (@{ content = $rendered } | ConvertTo-Json -Compress) 'during tokenization' | ConvertFrom-Json).tokens).Count
            if ([Math]::Abs($n - $want) -le 1000) { break }
            if (($len -ge $raw.Length) -and ($n -lt $want)) { break }   # whole file used and still short
            $len = [Math]::Min($raw.Length, [Math]::Max(1, [int]($len * $want / [Math]::Max(1, $n))))
        }
        if ([Math]::Abs($n - $want) -gt 1000) {
            $script:CorpusFail = "CORPUS SHORT: -LongCorpusFiles entry $Rep gives $n tokens from $($raw.Length) chars (want $want +-1000). Benchmark stopped before any further boot."
            throw $script:CorpusFail
        }
        $obj = [pscustomobject]@{ Text = $text; Rendered = $rendered; Hash = (Get-Sha12 $rendered); Tokens = $n; Keys = $keys }
        $script:BenchPrompts[$Rep] = $obj
        return $obj
    }

    # One long request: prompt from the rep's file, timings from /completion, validity and quality score.
    function Invoke-LongRequest {
        param($L, [int]$Rep)
        $bp = $null
        try {
            $v = Get-BenchVerdict $L 'pre-tokenize' 3
            if ($v -ne 'ok') { return (Set-BenchStop $L $v 'before tokenization') }
            $bp = Get-RepPrompt $Rep $L
            $v = Get-BenchVerdict $L 'pre-request' 3
            if ($v -ne 'ok') { return (Set-BenchStop $L $v 'before the request' $bp) }
            $n = if ($LongFixedOutput -gt 0) { $LongFixedOutput } else { $LongMaxTokens }
            $p = @{ prompt = $bp.Rendered; n_predict = $n; temperature = 0; seed = 42; cache_prompt = $false; stream = $false }
            if ($LongFixedOutput -gt 0) { $p.ignore_eos = $true }
            $j = Invoke-BenchPost $L '/completion' ($p | ConvertTo-Json -Compress) 'during the request' 1200 | ConvertFrom-Json
            $t = $j.timings
            $content = [string]$j.content
            $ans = @{}
            foreach ($ln in ($content -split "`r?`n")) {
                if ($ln -match '^\s*Q([1-8]):\s*(.+?)\s*$' -and -not $ans.ContainsKey([int]$matches[1])) { $ans[[int]$matches[1]] = $matches[2] }
            }
            $hits = 0
            for ($q = 1; $q -le 8; $q++) {
                if ($ans.ContainsKey($q) -and ((Normalize-Ans $ans[$q]) -eq (Normalize-Ans $bp.Keys[$q - 1]))) { $hits++ }
            }
            $finish = if ($t -and ([int]$t.predicted_n -ge $n)) { 'length' } else { 'stop' }
            $fails = @()
            if (-not $t) { $fails += 'no timings in response' } else {
                if ($null -eq $t.cache_n) { $fails += 'cache_n missing' } elseif ([int]$t.cache_n -ne 0) { $fails += "cache_n=$($t.cache_n) (want 0)" }
                if ($null -eq $t.prompt_n) { $fails += 'prompt_n missing' } elseif ([Math]::Abs([int]$t.prompt_n - $LongTokens) -gt 1000) { $fails += "prompt_n=$($t.prompt_n) (want $LongTokens +-1000)" }
                if ($null -eq $t.predicted_n) { $fails += 'predicted_n missing' }
                elseif ($LongFixedOutput -gt 0) { if ([int]$t.predicted_n -ne $LongFixedOutput) { $fails += "predicted_n=$($t.predicted_n) (want $LongFixedOutput)" } }
                elseif ([int]$t.predicted_n -lt 1) { $fails += 'predicted_n < 1' }
                if (-not ($t.prompt_per_second -gt 0)) { $fails += 'prompt_per_second not > 0' }
                if (-not ($t.predicted_per_second -gt 0)) { $fails += 'predicted_per_second not > 0' }
                if ((-not $LongFixedOutput) -and $finish -ne 'stop') { $fails += 'truncated (finish=length)' }
                if ($script:SpecMode -eq 'draft-mtp' -and $null -eq $t.draft_n) { $fails += 'draft_n missing (spec draft-mtp)' }
            }
            $dir = Join-Path $script:MSLogs 'long-outputs'
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $outFile = Join-Path $dir ("{0}-{1}-b{2}-u{3}-rep{4}.txt" -f $script:BenchStamp, $script:CurLabel, $script:CurBatch, $script:CurUbatch, $Rep)
            Set-Content -LiteralPath $outFile -Value ("content:`r`n" + $content + "`r`n`r`nreasoning_content: not returned by /completion") -Encoding UTF8
            $L.Bench = @{
                Status = $(if ($fails.Count) { 'INVALID' } else { 'OK' }); Reason = ($fails -join '; ')
                PromptHash = $bp.Hash; PromptTokens = $bp.Tokens; PromptN = $t.prompt_n; CacheN = $t.cache_n
                PromptMs = $t.prompt_ms; PromptPerSec = $t.prompt_per_second; PredictedN = $t.predicted_n
                PredictedPerSec = $t.predicted_per_second; DraftN = $t.draft_n; DraftAccepted = $t.draft_n_accepted
                QScore = "$hits/8"; FinishReason = $finish; OutputFile = $outFile
            }
            return ($fails.Count -eq 0)
        } catch {
            $msg = $_.Exception.Message
            if ($msg -match '^BENCHSTOP (LOWVRAM|NOVRAM) (.+)$') {
                return (Set-BenchStop $L $(if ($matches[1] -eq 'LOWVRAM') { 'low' } else { 'novram' }) $matches[2] $bp)
            }
            if ($msg -like 'CORPUS SHORT*') { $L.Bench = @{ Status = 'CORPUS SHORT'; Reason = $msg; PromptHash = '' }; return $false }
            $L.Bench = @{ Status = 'REQUEST FAILED'; Reason = $msg; PromptHash = $(if ($bp) { $bp.Hash } else { '' }) }
            return $false
        }
    }

    # ---- image mode (-BenchImage): one server; prime, text follow-up, image follow-up, text baseline ----
    $script:ImagePrefixes = @{}
    $script:ImageQ = "Look at the image. Answer with exactly eight lines and nothing else, each line as 'Q<n>: <answer>'. Q1 to Q4: the four codes in the fine print, top to bottom. Q5: how many red circles. Q6: how many blue squares. Q7: the grid label of the green triangle. Q8: the grid label of the yellow star."
    $script:PrimeQ = 'Task: summarize the text above in three sentences.'

    # Deterministic PNG chart from the rep number. Writes a keys sidecar (test use) next to it.
    function New-ImageFixture {
        param([int]$Rep, [int]$W, [int]$H)
        Add-Type -AssemblyName System.Drawing
        $rng = New-Object System.Random (9001 * $Rep + 11)
        $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
        $codes = @(1..4 | ForEach-Object { -join (1..6 | ForEach-Object { $chars[$rng.Next($chars.Length)] }) })
        # One shape per cell slot (16 slots, seeded order), so no two shapes share a slot and none overlap.
        $nRed = $rng.Next(2, 6); $nBlue = $rng.Next(2, 6)
        $perm = @(0..15)
        for ($i = 15; $i -gt 0; $i--) { $j = $rng.Next($i + 1); $t = $perm[$i]; $perm[$i] = $perm[$j]; $perm[$j] = $t }
        $gTri = $perm[0]; $gStar = $perm[1]
        $redSlots = @($perm[2..(1 + $nRed)]); $blueSlots = @($perm[(2 + $nRed)..(1 + $nRed + $nBlue)])
        $cell = { param([int]$i) ('ABCD'[$i % 4]) + ('1234'[[Math]::Floor($i / 4)]) }
        $bmp = New-Object System.Drawing.Bitmap $W, $H
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.Clear([System.Drawing.Color]::White)
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
        $pen = New-Object System.Drawing.Pen -ArgumentList @([System.Drawing.Color]::Gray, [float]([Math]::Max(2, $W / 800)))
        # Chart area: 9 %..86 % of the height (title above, fine print below).
        $top = 0.09 * $H; $cw = $W / 4; $ch = 0.77 * $H / 4
        $fLbl = New-Object System.Drawing.Font 'Arial', ([float]($H / 40)), ([System.Drawing.FontStyle]::Regular), ([System.Drawing.GraphicsUnit]::Pixel)
        for ($i = 0; $i -lt 16; $i++) {
            $x = ($i % 4) * $cw; $y = $top + [Math]::Floor($i / 4) * $ch
            $g.DrawRectangle($pen, [float]$x, [float]$y, [float]$cw, [float]$ch)
            $g.DrawString((& $cell $i), $fLbl, [System.Drawing.Brushes]::DimGray, [float]($x + 6), [float]($y + 4))
        }
        $fTitle = New-Object System.Drawing.Font 'Arial', ([float]($H / 25)), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
        $g.DrawString('SITE CHART', $fTitle, [System.Drawing.Brushes]::Black, [float]($W * 0.35), [float]($H * 0.02))
        # Slot box of cell $i: a square of half the cell size, centred. Returns @(x, y, size, size).
        $slotBox = { param([int]$i) $x = ($i % 4) * $cw; $y = $top + [Math]::Floor($i / 4) * $ch; $s = 0.5 * [Math]::Min($cw, $ch); @(($x + ($cw - $s) / 2), ($y + ($ch - $s) / 2), $s, $s) }
        # Layout check: every slot's shape starts below its cell label band (label at +4 px, about 1.3 x font size).
        for ($i = 0; $i -lt 16; $i++) {
            $b = & $slotBox $i
            $labelBottom = $top + [Math]::Floor($i / 4) * $ch + 4 + 1.3 * $H / 40
            if ($b[1] -lt $labelBottom) { throw "fixture layout error: slot $i shape top $($b[1]) is inside its label band ($labelBottom)" }
        }
        foreach ($s in $redSlots) {
            $b = & $slotBox $s
            $g.FillEllipse([System.Drawing.Brushes]::Red, [float]$b[0], [float]$b[1], [float]$b[2], [float]$b[2])
        }
        foreach ($s in $blueSlots) {
            $b = & $slotBox $s
            $g.FillRectangle([System.Drawing.Brushes]::Blue, [float]$b[0], [float]$b[1], [float]$b[2], [float]$b[2])
        }
        $b = & $slotBox $gTri
        $tri = @(([System.Drawing.PointF]::new([float]($b[0] + $b[2] / 2), [float]$b[1])), ([System.Drawing.PointF]::new([float]$b[0], [float]($b[1] + $b[3]))), ([System.Drawing.PointF]::new([float]($b[0] + $b[2]), [float]($b[1] + $b[3]))))
        $g.FillPolygon([System.Drawing.Brushes]::Green, [System.Drawing.PointF[]]$tri)
        $b = & $slotBox $gStar
        $star = @()
        for ($p = 0; $p -lt 10; $p++) {
            $rad = if ($p % 2 -eq 0) { $b[2] / 2 } else { $b[2] / 4.5 }
            $ang = [Math]::PI / 2 + $p * [Math]::PI / 5
            $star += [System.Drawing.PointF]::new([float]($b[0] + $b[2] / 2 + $rad * [Math]::Cos($ang)), [float]($b[1] + $b[3] / 2 - $rad * [Math]::Sin($ang)))
        }
        $g.FillPolygon([System.Drawing.Brushes]::Gold, [System.Drawing.PointF[]]$star)
        $fFine = New-Object System.Drawing.Font 'Arial', ([float][Math]::Max(8, $H / 180)), ([System.Drawing.FontStyle]::Regular), ([System.Drawing.GraphicsUnit]::Pixel)
        for ($c = 0; $c -lt 4; $c++) {
            $g.DrawString("Ref $($c + 1): $($codes[$c])", $fFine, [System.Drawing.Brushes]::Black, [float]($W * 0.02), [float]($H * 0.9 + $c * $H / 150))
        }
        $dir = Join-Path $script:MSLogs 'image-fixtures'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $base = Join-Path $dir ("image-rep{0}-{1}x{2}" -f $Rep, $W, $H)
        $bmp.Save("$base.png", [System.Drawing.Imaging.ImageFormat]::Png)
        $g.Dispose(); $bmp.Dispose()
        $keys = @($codes[0], $codes[1], $codes[2], $codes[3], "$nRed", "$nBlue", (& $cell $gTri), (& $cell $gStar))
        $lines = @(); for ($q = 0; $q -lt 8; $q++) { $lines += "Q$($q + 1): $($keys[$q])" }
        Set-Content -LiteralPath "$base.keys.txt" -Value $lines -Encoding ASCII
        $bytes = [IO.File]::ReadAllBytes("$base.png")
        return [pscustomobject]@{ Keys = $keys; Base64 = [Convert]::ToBase64String($bytes); Bytes = $bytes.Length; Path = "$base.png" }
    }

    # Prefix: corpus excerpt from the start of the rep's file, trimmed to -LongTokens (no wrap, no repeat).
    function Get-ImagePrefix {
        param([int]$Rep, $L)
        if ($script:CorpusFail) { throw $script:CorpusFail }
        if ($script:ImagePrefixes.ContainsKey($Rep)) { return $script:ImagePrefixes[$Rep] }
        $script:TokDeadline = (Get-Date).AddSeconds(900)
        $raw = Get-Content -LiteralPath $script:LongFiles[$Rep - 1] -Raw -Encoding UTF8
        $nonce = Get-Sha12 ("image;rep=$Rep;file=" + (Get-Sha12 $raw))
        $want = $LongTokens
        $len = [Math]::Min($raw.Length, [int]($want * 4))
        for ($i = 0; $i -lt 5; $i++) {
            $text = "Run nonce: $nonce`n`n" + $raw.Substring(0, $len)
            $rendered = Get-LongRendered $L $text
            Assert-PrepTime
            $n = @((Invoke-BenchPost $L '/tokenize' (@{ content = $rendered } | ConvertTo-Json -Compress) 'during tokenization' | ConvertFrom-Json).tokens).Count
            if ([Math]::Abs($n - $want) -le 1000) { break }
            if (($len -ge $raw.Length) -and ($n -lt $want)) { break }
            $len = [Math]::Min($raw.Length, [Math]::Max(1, [int]($len * $want / [Math]::Max(1, $n))))
        }
        if ([Math]::Abs($n - $want) -gt 1000) {
            $script:CorpusFail = "CORPUS SHORT: -LongCorpusFiles entry $Rep gives $n tokens from $($raw.Length) chars (want $want +-1000). Benchmark stopped before any further boot."
            throw $script:CorpusFail
        }
        $obj = [pscustomobject]@{ Text = $text; Tokens = $n }
        $script:ImagePrefixes[$Rep] = $obj
        return $obj
    }

    function New-ImageMessages {
        param([string]$Prefix, [string]$Question, $Image)
        $parts = @(@{ type = 'text'; text = $Prefix })
        if ($Image) { $parts += @{ type = 'image_url'; image_url = @{ url = ('data:image/png;base64,' + $Image.Base64) } } }
        $parts += @{ type = 'text'; text = $Question }
        return @(@{ role = 'user'; content = $parts })
    }

    # Chat body. "messages" is always a JSON array (server-common.cpp: must be an array), even with one item.
    function New-ChatBody {
        param($Messages, [hashtable]$Fields)
        $items = @($Messages | ForEach-Object { ConvertTo-Json $_ -Depth 12 -Compress })
        if ($items.Count -eq 0) { throw 'chat body: no messages' }
        $head = ConvertTo-Json $Fields -Depth 12 -Compress
        $sep = if ($Fields.Count) { ',' } else { '' }
        $body = $head.Substring(0, $head.Length - 1) + $sep + '"messages":[' + ($items -join ',') + ']}'
        if ($body -notmatch '"messages":\[\{') { throw 'chat body: messages is not a JSON array' }
        return $body
    }

    # Rendered prompt text of a message list (no generation, no media). Used to check prefix reuse.
    function Get-ChatRender {
        param($L, $Messages)
        $body = New-ChatBody $Messages @{ chat_template_kwargs = @{ enable_thinking = ($LongThinking -eq 'on') } }
        return ((Invoke-BenchPost $L '/apply-template' $body 'during tokenization' | ConvertFrom-Json).prompt)
    }

    function Get-CommonPrefixLen {
        param([string]$A, [string]$B)
        $n = [Math]::Min($A.Length, $B.Length); $i = 0
        while (($i -lt $n) -and ($A[$i] -ceq $B[$i])) { $i++ }
        return $i
    }

    # REUSE class for a step: full (>= 90 % of the earlier total), partial (some), none. A measurement, not a failure.
    function Get-ReuseClass {
        param([int]$CacheN, [int]$BaseTotal)
        if ($CacheN -ge [int](0.9 * $BaseTotal)) { return 'full' }
        if ($CacheN -gt 0) { return 'partial' }
        return 'none'
    }

    # One chat request on the same server. $L.Stage labels the VRAM minima for this stage.
    function Invoke-ChatStage {
        param($L, [string]$Stage, $Messages, [int]$MaxTokens)
        $L.Stage = $Stage
        try {
            $v = Get-BenchVerdict $L 'pre-request' 3
            if ($v -ne 'ok') { throw ('BENCHSTOP ' + $(if ($v -eq 'low') { 'LOWVRAM' } else { 'NOVRAM' }) + " before $Stage") }
            $body = New-ChatBody $Messages @{ max_tokens = $MaxTokens; temperature = 0; seed = 42; cache_prompt = $true; stream = $false
                       chat_template_kwargs = @{ enable_thinking = ($LongThinking -eq 'on') } }
            return (Invoke-BenchPost $L '/v1/chat/completions' $body 'during the request' 1200 | ConvertFrom-Json)
        } finally {
            $L.Stage = ''
        }
    }

    function Invoke-ImageRequest {
        param($L, [int]$Rep)
        $bp = $null
        try {
            $v = Get-BenchVerdict $L 'pre-tokenize' 3
            if ($v -ne 'ok') { return (Set-BenchStop $L $v 'before tokenization') }
            $bp = Get-ImagePrefix $Rep $L
            $img = New-ImageFixture $Rep $script:ImageW $script:ImageH
            # Real continuation: prime user turn, the assistant reply that came back (content only, no
            # reasoning_content, so the history is the same text for every follow-up), then the new user turn.
            $u1 = @(New-ImageMessages $bp.Text $script:PrimeQ $null)
            $pr = Invoke-ChatStage $L 'prime' $u1 32
            $a1 = [string]$pr.choices[0].message.content
            $hist = @($u1 + @(@{ role = 'assistant'; content = $a1 }))
            $txtUser = @{ role = 'user'; content = [string]$script:ImageQ }
            $imgUser = @{ role = 'user'; content = @(@{ type = 'image_url'; image_url = @{ url = ('data:image/png;base64,' + $img.Base64) } }, @{ type = 'text'; text = $script:ImageQ }) }
            $fo = Invoke-ChatStage $L 'follow' ($hist + @($txtUser)) 32
            $im = Invoke-ChatStage $L 'image' ($hist + @($imgUser)) 256
            $fails = @()
            $tp = $pr.timings; $tf = $fo.timings; $ti = $im.timings
            foreach ($x in @(@('prime', $tp), @('text follow', $tf), @('image', $ti))) {
                if (-not $x[1]) { $fails += "$($x[0]) no timings" }
            }
            # Render check: is the prime render a prefix of the text follow-up render? (recorded, not a failure)
            $rp = Get-ChatRender $L $u1
            $rf = Get-ChatRender $L ($hist + @($txtUser))
            $cp = Get-CommonPrefixLen $rp $rf
            $renderPrefix = if ($cp -eq $rp.Length) { 'full' } else { "partial $cp of $($rp.Length) chars" }
            $primeTot = [int]$tp.cache_n + [int]$tp.prompt_n
            $textTot = if ($tf) { [int]$tf.cache_n + [int]$tf.prompt_n } else { 0 }
            $imgTot = if ($ti) { [int]$ti.cache_n + [int]$ti.prompt_n } else { 0 }
            $imgTok = 0
            if ($fails.Count -eq 0) {
                if ([int]$tp.cache_n -ne 0) { $fails += "prime cache_n=$($tp.cache_n) (want 0)" }
                if ([Math]::Abs([int]$tp.prompt_n - $LongTokens) -gt 1000) { $fails += "prime prompt_n=$($tp.prompt_n) (want $LongTokens +-1000)" }
                # Image tokens from totals: same history and same question text, the only difference is the image.
                $imgTok = $imgTot - $textTot
                if (($imgTok -lt 1) -or ($imgTok -gt ($ImageMaxTokens + 64))) { $fails += "image tokens=$imgTok from totals (want 1..$($ImageMaxTokens + 64))" }
                if ([string]$im.choices[0].finish_reason -ne 'stop') { $fails += "image finish=$($im.choices[0].finish_reason) (want stop, no truncation)" }
                if (([int]$ti.predicted_n -lt 1)) { $fails += 'image predicted_n < 1' }
                if (($imgTot + 256) -gt 262144) { $fails += 'image request exceeds -c 262144' }
                if ($script:SpecMode -eq 'draft-mtp' -and $null -eq $ti.draft_n) { $fails += 'draft_n missing (spec draft-mtp)' }
            }
            $content = [string]$im.choices[0].message.content
            $reason = [string]$im.choices[0].message.reasoning_content
            $ans = @{}
            foreach ($ln in ($content -split "`r?`n")) {
                if ($ln -match '^\s*Q([1-8]):\s*(.+?)\s*$' -and -not $ans.ContainsKey([int]$matches[1])) { $ans[[int]$matches[1]] = $matches[2] }
            }
            $hits = 0
            for ($q = 1; $q -le 8; $q++) {
                if ($ans.ContainsKey($q) -and ((Normalize-Ans $ans[$q]) -eq (Normalize-Ans $img.Keys[$q - 1]))) { $hits++ }
            }
            $dir = Join-Path $script:MSLogs 'long-outputs'
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $outFile = Join-Path $dir ("{0}-{1}-image-{2}x{3}-rep{4}.txt" -f $script:BenchStamp, $script:CurLabel, $script:ImageW, $script:ImageH, $Rep)
            Set-Content -LiteralPath $outFile -Value ("content:`r`n" + $content + "`r`n`r`nreasoning_content:`r`n" + $reason) -Encoding UTF8
            $L.Bench = @{
                Status = $(if ($fails.Count) { 'INVALID' } else { 'OK' }); Reason = ($fails -join '; ')
                PromptHash = (Get-Sha12 $bp.Text); PromptTokens = $bp.Tokens; PromptN = $tp.prompt_n; CacheN = $ti.cache_n
                PromptMs = $ti.prompt_ms; PromptPerSec = $ti.prompt_per_second; PredictedN = $ti.predicted_n; PredictedPerSec = $ti.predicted_per_second
                DraftN = $ti.draft_n; DraftAccepted = $ti.draft_n_accepted; QScore = "$hits/8"; FinishReason = [string]$im.choices[0].finish_reason
                OutputFile = $outFile; ImageTokens = $imgTok; ImageBytes = $img.Bytes
                ImageSize = "$($script:ImageW)x$($script:ImageH)"; RenderPrefix = $renderPrefix
                PrimeTotal = $primeTot; ImagePromptN = $ti.prompt_n; TextCacheN = $tf.cache_n; TextPromptN = $tf.prompt_n
                TextTotal = $textTot; ImageTotal = $imgTot
                ReuseText = (Get-ReuseClass ([int]$tf.cache_n) $primeTot); ReuseImage = (Get-ReuseClass ([int]$ti.cache_n) $textTot)
            }
            return ($fails.Count -eq 0)
        } catch {
            $msg = $_.Exception.Message
            if ($msg -match '^BENCHSTOP (LOWVRAM|NOVRAM) (.+)$') {
                return (Set-BenchStop $L $(if ($matches[1] -eq 'LOWVRAM') { 'low' } else { 'novram' }) $matches[2] $bp)
            }
            if ($msg -like 'CORPUS SHORT*') { $L.Bench = @{ Status = 'CORPUS SHORT'; Reason = $msg; PromptHash = '' }; return $false }
            $L.Bench = @{ Status = 'REQUEST FAILED'; Reason = $msg; PromptHash = $(if ($bp) { Get-Sha12 $bp.Text } else { '' }) }
            return $false
        }
    }

    function Add-CsvRow {
        param([string]$Path, $Row)
        if (-not (Test-Path -LiteralPath $Path)) { $Row | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding ASCII }
        else { ($Row | ConvertTo-Csv -NoTypeInformation | Select-Object -Skip 1) | Add-Content -LiteralPath $Path -Encoding ASCII }
    }

    function New-BenchRow {
        param($Tc, $Cr, [int]$Rep, [int]$Order)
        $b = if ($Cr.Bench) { $Cr.Bench } else { @{} }
        $v = if ($Cr.Vram) { $Cr.Vram } else { @{} }
        $r = if ($Cr.ReqMin) { $Cr.ReqMin } else { @{} }
        return [pscustomobject]@{
            Setup = $Tc.Name; Model = $Tc.Model; K = $Tc.Kv; V = $Tc.KvV; Split = $Tc.Split; Mm = $Tc.Mm; OvTensor = $Tc.OvTensor
            Batch = $Tc.Batch; Ubatch = $Tc.Ubatch; Rep = $Rep; Order = $Order; PromptHash = $b.PromptHash
            PromptN = $b.PromptN; CacheN = $b.CacheN; PromptMs = $b.PromptMs; PromptPerSec = $b.PromptPerSec
            PredictedN = $b.PredictedN; PredictedPerSec = $b.PredictedPerSec; DraftN = $b.DraftN; DraftNAccepted = $b.DraftAccepted
            VramBoot3080Min = $v['3080.minfree']; VramBoot5070TiMin = $v['5070Ti.minfree']
            VramReq3080Min = $r['3080']; VramReq5070TiMin = $r['5070Ti']
            BootSeconds = $Cr.BootSeconds; Status = $Cr.Status; Reason = $Cr.Reason; CleanupOk = $Cr.CleanupOk
            ServerPid = $Cr.ServerPid; LogFile = $Cr.LogFile
            Spec = $script:SpecMode; ImageMinTokens = $ImageMinTokens; ImageMaxTokens = $ImageMaxTokens
            Mode = $(if ($script:ImageMode) { 'image' } elseif ($script:LongMode) { 'long' } else { 'bench' })
            LowMarginBoot = $(if ($v.ContainsKey('3080.minfree')) { (($v['3080.minfree'] -lt $MinFreeMiB) -or ($v['5070Ti.minfree'] -lt $MinFreeMiB)) } else { '' })
            LowMarginReq = $(if ($r.ContainsKey('3080')) { (($r['3080'] -lt $MinFreeMiB) -or ($r['5070Ti'] -lt $MinFreeMiB)) } else { '' })
            QScore = $b.QScore; FinishReason = $b.FinishReason; OutputFile = $b.OutputFile
            ImageSize = $b.ImageSize; ImageTokens = $b.ImageTokens; ImageBytes = $b.ImageBytes
            PrimeTotal = $b.PrimeTotal; ImagePromptN = $b.ImagePromptN; TextCacheN = $b.TextCacheN; TextPromptN = $b.TextPromptN
            TextTotal = $b.TextTotal; ImageTotal = $b.ImageTotal; ReuseText = $b.ReuseText; ReuseImage = $b.ReuseImage; RenderPrefix = $b.RenderPrefix
            VramPrimeReq3080Min = $r['prime.3080']; VramPrimeReq5070TiMin = $r['prime.5070Ti']
            VramFollowReq3080Min = $r['follow.3080']; VramFollowReq5070TiMin = $r['follow.5070Ti']
            VramImageReq3080Min = $r['image.3080']; VramImageReq5070TiMin = $r['image.5070Ti']
            VramBaselineReq3080Min = $r['baseline.3080']; VramBaselineReq5070TiMin = $r['baseline.5070Ti']
            LowMarginStages = $(if (@($r.Keys | Where-Object { $_ -like '*.*' }).Count) { [bool](@($r.Keys | Where-Object { $_ -like '*.*' -and $r[$_] -lt $MinFreeMiB }).Count) } else { '' })
        }
    }

    $setups = @($script:BenchSetupDefs | Where-Object { (-not $BenchSetups) -or ($BenchSetups -contains $_.Name) })
    if ($BenchSplit) { $setups[0].Split = $BenchSplit }
    if ($BenchMm) { $setups[0].Mm = $BenchMm }
    if ($BenchOvTensor) { $setups[0].OvTensor = $BenchOvTensor }
    $batches = @(@(1024, 128), @(2048, 128), @(2048, 256), @(2048, 512))
    if ($BenchBatches) {
        $batches = @()
        foreach ($pair in $BenchBatches.Split(',')) { $q = $pair.Split('/'); $batches += , @([int]$q[0], [int]$q[1]) }
    }
    if ($BenchSpec) { $script:SpecMode = $BenchSpec }
    if ($BenchImage) {
        $script:ImageMode = $true
        $parts = $ImageSize.Split('x'); $script:ImageW = [int]$parts[0]; $script:ImageH = [int]$parts[1]
    }
    if ($BenchLong) {
        $script:LongMode = $true
        $script:LongFiles = @($LongCorpusFiles)
        $Reps = $script:LongFiles.Count
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:BenchStamp = $stamp
    $pfx = if ($script:ImageMode) { "w8-image" } else { "w8-bench" }
    $csvPath = Join-Path $script:MSLogs "$pfx-$stamp.csv"
    $sumPath = Join-Path $script:MSLogs "$pfx-summary-$stamp.csv"
    $script:BenchCorpus = Get-BenchCorpus
    if (-not $script:BenchCorpus) { Write-Host 'refusing: no corpus text in this folder' -ForegroundColor Red; exit 2 }
    $script:BenchPrompts = @{}
    $script:CorpusFail = $null
    $script:LowAt = @{}
    $rows = @()
    $order = 0
    Write-Host ("=== W8 benchmark: {0} setups x 4 batch configs x {1} reps = {2} boots -> {3}" -f $setups.Count, $Reps, ($setups.Count * 4 * $Reps), $csvPath) -ForegroundColor Cyan

    $aborted = $false
    $novramRuns = 0
    $abortMsg = 'ABORT: cleanup failed; the benchmark stopped.'
    for ($rep = 1; $rep -le $Reps -and -not $aborted; $rep++) {
        $cfgs = @()
        foreach ($s in $setups) { foreach ($b in $batches) { $cfgs += [pscustomobject]@{ S = $s; B = $b[0]; U = $b[1] } } }
        $rng = New-Object System.Random (20260611 + $rep)
        for ($i = $cfgs.Count - 1; $i -gt 0; $i--) { $j = $rng.Next($i + 1); $tmp = $cfgs[$i]; $cfgs[$i] = $cfgs[$j]; $cfgs[$j] = $tmp }
        foreach ($c in $cfgs) {
            $order++
            $tc = [pscustomobject]@{ Name = $c.S.Name; Model = $c.S.Model; Split = $c.S.Split; Ctx = 262144; OvTensor = $c.S.OvTensor
                                     Mm = $c.S.Mm; Batch = $c.B; Ubatch = $c.U; Kv = 'q8_0'; KvV = $c.S.V }
            $lk = "$($c.S.Name)|$($c.S.Split)|$($c.S.Mm)|$($c.S.OvTensor)"   # skip identity: setup + layout
            $script:CurLabel = $c.S.Name; $script:CurBatch = $c.B; $script:CurUbatch = $c.U
            if ($script:LowAt.ContainsKey($lk) -and ($c.U -ge $script:LowAt[$lk])) {
                Write-Host ("=== SKIP {0} b{1}/u{2} rep {3}: LOWVRAM at ubatch {4} earlier in this setup" -f $tc.Name, $tc.Batch, $tc.Ubatch, $rep, $script:LowAt[$lk]) -ForegroundColor Yellow
                $cr = [pscustomobject]@{ Status = 'SKIP LOWVRAM'; Reason = "ubatch >= $($script:LowAt[$lk]) aborted earlier in this setup"; CleanupOk = $true
                                         ServerPid = ''; Vram = @{}; ReqMin = @{}; Bench = $null; BootSeconds = ''; LogFile = '' }
            } else {
                $cr = Test-Config $tc '' { param($L) Invoke-BenchRequest $L $rep }
                if ($cr.Bench -and ($cr.Bench.Status -eq 'LOWVRAM')) {
                    if (-not $script:LowAt.ContainsKey($lk) -or ($c.U -lt $script:LowAt[$lk])) { $script:LowAt[$lk] = $c.U }
                }
            }
            $row = New-BenchRow $tc $cr $rep $order
            $rows += $row
            Add-CsvRow $csvPath $row
            Write-Host ("  [{0}] rep {1} {2} b{3}/u{4}: {5}" -f $order, $rep, $tc.Name, $tc.Batch, $tc.Ubatch, $cr.Status) -ForegroundColor Cyan
            if ($script:CorpusFail) { $abortMsg = $script:CorpusFail; $aborted = $true; break }
            $novramRuns = if ($cr.Status -eq 'NOVRAM') { $novramRuns + 1 } else { 0 }
            if ($novramRuns -ge 2) { $abortMsg = 'ABORT: 2 consecutive NOVRAM runs; VRAM cannot be verified. Stopping the benchmark.'; $aborted = $true; break }
            if ($script:CleanupFailed) { $aborted = $true; break }
            Start-Sleep -Seconds 10
        }
    }

    # Summary of completed runs, per setup and batch/ubatch.
    $okRows = @($rows | Where-Object { $_.Status -eq 'PASS' })
    $sum = @($okRows | Group-Object -Property Setup, Split, Mm, OvTensor, Batch, Ubatch | ForEach-Object {
        $m = @($_.Group)
        $pp = $m | Measure-Object -Property PromptPerSec -Average -Minimum -Maximum
        $dc = $m | Measure-Object -Property PredictedPerSec -Average -Minimum -Maximum
        $ac = @($m | Where-Object { [double]$_.DraftN -gt 0 } | ForEach-Object { [double]$_.DraftNAccepted / [double]$_.DraftN })
        $f3 = @($m | Where-Object { $_.VramReq3080Min -ne '' } | ForEach-Object { [int]$_.VramReq3080Min })
        $f5 = @($m | Where-Object { $_.VramReq5070TiMin -ne '' } | ForEach-Object { [int]$_.VramReq5070TiMin })
        [pscustomobject]@{
            Setup = $m[0].Setup; Split = $m[0].Split; Mm = $m[0].Mm; OvTensor = $m[0].OvTensor; Batch = $m[0].Batch; Ubatch = $m[0].Ubatch; N = $m.Count
            PromptTpsMean = [Math]::Round($pp.Average, 1); PromptTpsMin = [Math]::Round($pp.Minimum, 1); PromptTpsMax = [Math]::Round($pp.Maximum, 1)
            DecodeTpsMean = [Math]::Round($dc.Average, 1); DecodeTpsMin = [Math]::Round($dc.Minimum, 1); DecodeTpsMax = [Math]::Round($dc.Maximum, 1)
            DraftAcceptMean = $(if ($ac.Count) { [Math]::Round((($ac | Measure-Object -Average).Average), 3) } else { '' })
            LowestFree3080Mib = $(if ($f3.Count) { ($f3 | Measure-Object -Minimum).Minimum } else { '' })
            LowestFree5070TiMib = $(if ($f5.Count) { ($f5 | Measure-Object -Minimum).Minimum } else { '' })
        }
    })
    if ($sum.Count) { $sum | Export-Csv -LiteralPath $sumPath -NoTypeInformation -Encoding ASCII }
    Write-Host "`n=== Benchmark summary (PASS runs only) ===" -ForegroundColor Cyan
    if ($sum.Count) { $sum | Format-Table -AutoSize | Out-Host } else { Write-Host '  no PASS runs' }
    $counts = $rows | Group-Object Status | ForEach-Object { "$($_.Name)=$($_.Count)" }
    Write-Host ("status counts: {0}" -f ($counts -join ', '))
    Write-Host "CSV: $csvPath"
    Write-Host "summary: $sumPath"
    if ($aborted) { Write-Host $abortMsg -ForegroundColor Red; exit 1 }
    exit 0
}

$testCases = @()
if ($FullMatrix) {
    $ctxSorted = @($Contexts | Sort-Object)
    foreach ($model in $Models) {
        foreach ($split in $Splits) {
            foreach ($ot in $OvTensors) {
                foreach ($mm in $MmOptions) {
                    foreach ($bu in $BatchUbatch) {
                        foreach ($ctx in $ctxSorted) {
                            $testCases += [pscustomobject]@{
                                Model = $model
                                Split = $split
                                Ctx = $ctx
                                OvTensor = $ot
                                Mm = $mm
                                Batch = $bu[0]
                                Ubatch = $bu[1]
                                Kv = 'q8_0'
                                KvV = 'q8_0'
                            }
                        }
                    }
                }
            }
        }
    }
} else {
    $testCases = @($defaultCases | Where-Object { (-not $Only) -or ($_.Name -eq $Only) })
}

Write-Host "=== W8 $(if ($FullMatrix) { 'Full matrix' } else { 'Certification' }): $($testCases.Count) test cases ===" -ForegroundColor Cyan
$testCases | Format-Table Model, Split, Ctx, OvTensor, Mm, Batch, Ubatch, Kv, KvV | Out-Host

$results = @()
$failedAt = @{}
$passed = 0
$failed = 0
$skipped = 0

try {
    foreach ($tc in $testCases) {
        $key = '{0}|{1}|{2}|{3}|{4}x{5}|{6}|{7}' -f $tc.Model, $tc.Split, $tc.OvTensor, $tc.Mm, $tc.Batch, $tc.Ubatch, $tc.Kv, $tc.KvV
        if ($FullMatrix -and $failedAt.ContainsKey($key) -and ($tc.Ctx -gt $failedAt[$key])) {
            Write-Host ("`n=== SKIP {0} @ {1}: larger than failed ctx {2} for this config ===" -f $tc.Model, $tc.Ctx, $failedAt[$key]) -ForegroundColor Yellow
            $results += New-Row $tc ([pscustomobject]@{ Status = 'SKIP'; Passed = $false; ServerPid = ''; CleanupOk = $true; Reason = "larger than failed ctx $($failedAt[$key])" })
            $skipped++
            continue
        }

        $cr = Test-Config $tc (Get-CaseCacheDir $tc)
        $results += New-Row $tc $cr
        if ($cr.Passed) { $passed++ } else { $failed++ }
        if ($FullMatrix -and (-not $cr.Passed) -and ((-not $failedAt.ContainsKey($key)) -or ($tc.Ctx -lt $failedAt[$key]))) {
            $failedAt[$key] = $tc.Ctx
        }
        Write-Host ("  Result: PASS={0} FAIL={1} SKIP={2}" -f $passed, $failed, $skipped)
        if ($script:CleanupFailed) {
            Write-Host "ABORT: cleanup failed, the owned server may still be running. Stopping the run." -ForegroundColor Red
            break
        }
        Start-Sleep -Seconds 10
    }
} finally {
    if ($results.Count) { $results | Export-Csv $LogFile -NoTypeInformation }
}

Write-Host "`n=== Matrix Summary ===" -ForegroundColor Cyan
$results | Format-Table Model, Split, Ctx, OvTensor, Mm, Batch, Ubatch, Kv, KvV, Status, Reason | Out-Host
Write-Host "Logged to $LogFile"
if ($script:CleanupFailed -or ($failed -gt 0)) { exit 1 }
exit 0
