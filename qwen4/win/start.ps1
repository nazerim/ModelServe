<#
  qwen4/win/start.ps1  -  detached start of the ISOLATED Qwen4 server, with readiness.
  Run it through start.cmd (AllSigned box).

      start.cmd -DryRun                # run ALL gates, show resolved command, start nothing
      start.cmd                        # real boot, then poll /health until ready or failure
      start.cmd -Ctx 65536 -Split 50,50    # unvalidated probe (README: measure, don't assume)
      start.cmd -SkipGpuCheck          # knowingly bypass the 512 MiB headroom gate
      set QWEN4_BIN=qdc && start.cmd   # fork build + disk prompt cache (README "Binary tracks")
      start.cmd -NoCacheDisk           # qdc track only: boot without the disk prompt cache
      start.cmd -SpecType draft-mtp    # MTP opt-in: -SpecNMax 1..8 (default 2), -BackendSampling adds -bs; disk cache forced off

  Review-enforced structure:
    * NO passthrough: only the named, allowlist-validated parameters are forwarded, and
      every forwarded element is asserted free of quotes/control chars before the spawn.
      -Bind is fully resolved HERE (shared resolver) before anything is spawned; serve.ps1
      re-resolves the literal at its own boundary.
    * Gates run early for feedback and are RE-CHECKED inside the shared start/stop mutex
      immediately before launch. STRICT inventories: a failed CIM query is ambiguous and
      refuses - it is never read as "no processes".
    * server.state (sentinel v1, strict schema, atomic writes) carries a per-launch
      run_token written BEFORE the wrapper spawns; the wrapper's PID+ticks are published
      under the SAME mutex hold, and serve.ps1 publishes the NATIVE PID+ticks under the
      mutex before the native process resumes (suspended create via Q4Launch.exe). There
      is no window in which a running native server is unrecorded.
    * Corrupt/legacy/unreadable state is NEVER overwritten: refusal + manual resolution.
      Stale state (recorded processes provably gone, no suspects) is cleared only under
      a cleanly-acquired lock; an ABANDONED mutex is owned but recovered conservatively
      (no clearing, no boot with any state present).
    * The readiness phase runs unlocked (a boot may take minutes), but EVERY cleanup
      after it re-acquires the mutex, reloads server.state, and proceeds only while that
      state still identifies THIS exact launch (same run_token + wrapper PID). Cleanup
      is the SAME unified verified teardown stop.cmd uses - fail-closed, confirmed kills,
      state preserved on any ambiguity. A refused start prints PIDs and image paths only.
#>
[CmdletBinding()]
param(
    [int]$Port,
    [string]$Bind, [int]$Ctx, [string]$Ngl, [string]$Split, [string]$OvTensor,
    [string]$Alias, [int]$Batch, [int]$Ubatch, [string]$Kv, [string]$KvV, [int]$CacheRam,
    # MTP opt-in, forwarded verbatim to serve.ps1 (values validated via Get-Q4ValueRefusal):
    # -SpecType draft-mtp adds --spec-draft-n-max <-SpecNMax, serve default 2> and forces
    # the disk prompt cache off; -BackendSampling adds -bs. Unset = serve.ps1 default (none).
    [ValidateSet('none','draft-mtp')][string]$SpecType, [int]$SpecNMax,
    [switch]$BackendSampling,
    [int]$TimeoutSec = 0,            # 0 = config default (900)
    [switch]$NoVerify,
    [switch]$NoCacheDisk,            # qdc track only: skip the disk prompt cache (inert on b12973)
    [switch]$SkipGpuCheck,
    [switch]$DryRun
)

. (Join-Path $PSScriptRoot 'config.ps1')
Initialize-Q4Deployment
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
Assert-Q4TreeSafe -WithLogs                # directories AND files (state, logs + rotation targets)

$servePs1 = Join-Path $PSScriptRoot 'serve.ps1'
$Port     = if ($Port) { $Port } elseif ($env:QWEN4_PORT) { [int]$env:QWEN4_PORT } else { $script:Q4Port }
if (-not $TimeoutSec) { $TimeoutSec = [int]$script:Q4Defaults.Timeout }
$bindIn   = if ($Bind) { $Bind } elseif ($env:QWEN4_BIND) { $env:QWEN4_BIND } else { 'loopback' }
$outLog = Join-Path $script:Q4Logs 'server.out.log'     # NATIVE server stdout (via Q4Launch)
$errLog = Join-Path $script:Q4Logs 'server.err.log'     # NATIVE server stderr (via Q4Launch)
$wOutLog = Join-Path $script:Q4Logs 'wrapper.out.log'   # serve.ps1 wrapper's own output
$wErrLog = Join-Path $script:Q4Logs 'wrapper.err.log'

function Trunc($s, $n) { if (-not $s) { return '' }; $s = ($s | Out-String) -replace "\r?\n", ' '; if ($s.Length -le $n) { return $s } else { return $s.Substring(0, $n) + '...' } }
function Tail($paths, $n) {
    $out = @()
    foreach ($f in $paths) {
        if (Test-Path -LiteralPath $f) { $out += @(Get-Content -LiteralPath $f -Tail $n -ErrorAction SilentlyContinue) }
    }
    return $out
}
function Report-GateFail($fail) {
    Write-Host 'REFUSING to start - nothing was launched, written or changed:' -ForegroundColor Red
    $fail | ForEach-Object { Write-Host ("  " + $_) -ForegroundColor Red }
    Write-Host '  production stays untouched in every case above (check.cmd, README.md).' -ForegroundColor Red
}

# ---- bind resolves BEFORE anything is launched or written -------------------
$res = Resolve-Q4Bind -Bind $bindIn
if (-not $res.BindHost) {
    Write-Host ("refusing: -Bind '{0}' rejected: {1} (nothing was launched or written)" -f $bindIn, $res.Reason) -ForegroundColor Red
    Write-Host '  valid: loopback (default) or a literal IPv4 (README, "Daily use").' -ForegroundColor Red
    exit 1
}
$PollHost = if ($res.BindHost -eq '0.0.0.0') { '127.0.0.1' } else { $res.BindHost }

# ---- forwarded-argument allowlist ------------------------------------------
# Only the names below exist, each value must pass the shared validator, and anything
# unknown is refused by the parameter binder itself. This is the only bridge to serve.ps1.
$forward = @()
$badvals = @()
$whyTo = Get-Q4ValueRefusal -Name 'Timeout' -Value $TimeoutSec
if ($whyTo) { $badvals += $whyTo }
foreach ($name in @('Ctx','Ngl','Split','OvTensor','Alias','Batch','Ubatch','Kv','KvV','CacheRam','SpecType','SpecNMax')) {
    if ($PSBoundParameters.ContainsKey($name)) {
        $val = $PSBoundParameters[$name]
        $why = Get-Q4ValueRefusal -Name $name -Value $val
        if ($why) { $badvals += $why } else { $forward += ('-' + $name); $forward += ("" + $val) }
    }
}
if ($badvals.Count) {
    Write-Host 'refusing: forwarded values outside the allowlist (nothing was launched, read or written):' -ForegroundColor Red
    $badvals | ForEach-Object { Write-Host ("  " + $_) -ForegroundColor Red }
    exit 1
}
$why = Get-Q4ValueRefusal -Name 'Port' -Value $Port
if ($why) { Write-Host ("refusing: " + $why) -ForegroundColor Red; exit 1 }
$forward += '-Port', "$Port"
$forward += '-Bind', $res.BindHost            # literal, resolver-canonical - never a keyword
if ($NoVerify) { $forward += '-NoVerify' }
if ($NoCacheDisk) { $forward += '-NoCacheDisk' }
if ($BackendSampling) { $forward += '-BackendSampling' }
# Belt before the spawn: no forwarded element may contain a quote, control character or
# whitespace that could split argv (they are joined into one command line below).
foreach ($item in $forward) {
    if (("" + $item) -match '[\r\n`"'' ]|^$') {
        Write-Host ("refusing: forwarded element could not be quoted safely: " + (Trunc $item 40)) -ForegroundColor Red
        exit 1
    }
}

# ---- coexistence / headroom gates (early pass for feedback; re-run under lock) --
$fail = @(Get-Q4PrelaunchRefusals -Port $Port -SkipGpuCheck:$SkipGpuCheck)
if ($fail.Count) { Report-GateFail $fail; exit 1 }

if ($DryRun) {
    $dry = @($forward) + @('-DryRun')
    $self = Get-Q4SelfShell
    $selfArgs = @('-NoProfile', '-NonInteractive')
    if ($env:OS -eq 'Windows_NT') { $selfArgs += @('-ExecutionPolicy', 'Bypass') }
    # EAP lowered: a child usage line on stderr must be REPORTED here, not a terminating
    # NativeCommandError (the 5.1 trap Get-Q4Native documents).
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $self ($selfArgs + @('-File', $servePs1)) @dry 2>&1 | ForEach-Object { Write-Host ("  | " + ("" + $_)) }
    } finally { $ErrorActionPreference = $prevEap }
    $rc = $LASTEXITCODE
    if ($rc -eq 0) { Write-Host ("(gates passed; would poll http://{0}:{1}/health, logs {2})" -f $PollHost, $Port, $script:Q4Logs) }
    else { Write-Host '(OS gates passed, but serve.ps1 refused - see lines above; nothing would launch)' -ForegroundColor Red }
    exit $rc
}

# ---- isolated launch: gates re-checked under the shared mutex ---------------
$lock = Enter-Q4Mutex -TimeoutMs 5000
if (-not $lock.Held) {
    Write-Host ("another qwen4 start/stop holds '{0}' - refusing to race it" -f $script:Q4MutexName) -ForegroundColor Red
    exit 1
}
$childId = 0; $serveTicks = [long]0; $runToken = New-Q4RunToken
try {
    if ($lock.Abandoned) {
        Write-Host ("WARNING: '{0}' was ABANDONED (a previous holder died) - owned now, recovering conservatively." -f $script:Q4MutexName) -ForegroundColor Yellow
        $stA = Read-Q4State
        if ($stA.Status -ne 'absent') {
            Write-Host 'refusing: abandoned lock AND existing server.state - no stale clearing under a suspicious lock.' -ForegroundColor Red
            Write-Host '  run stop.cmd (verified teardown) or resolve the state by hand, then retry.' -ForegroundColor Red
            exit 1
        }
    }
    $fail2 = @(Get-Q4PrelaunchRefusals -Port $Port -SkipGpuCheck:$SkipGpuCheck)   # RECHECK under the lock
    if ($fail2.Count) { Report-GateFail $fail2; exit 1 }

    # ---- state disposition under the lock: never overwrite corrupt/legacy -----
    $st0 = Read-Q4State
    if ($st0.Status -eq 'corrupt' -or $st0.Status -eq 'unreadable') {
        Write-Host ("refusing: server.state is {0} ({1}) - corrupt/legacy state is NEVER overwritten." -f $st0.Status, $st0.Reason) -ForegroundColor Red
        Write-Host '  inspect it, confirm no processes of this tree remain (stop.cmd -VerifyOnly), then remove it BY HAND.' -ForegroundColor Red
        exit 1
    }
    if ($st0.Status -eq 'ok') {
        # gates above already refused a LIVE recorded boot; reaching here means the
        # recorded wrapper is gone/reused. reused = ambiguous = refuse. gone = stale:
        # clear ONLY with a strict, suspect-free inventory and a clean (non-abandoned) lock.
        $oW = Open-Q4Process ([int]$st0.State['serve_pid']) ([long]$st0.State['serve_ticks'])
        if ($oW.Proc) { $oW.Proc.Dispose() }
        if ($oW.State -eq 'reused' -or $oW.State -eq 'unreadable') {
            Write-Host ("refusing: recorded wrapper identity is {0} - ambiguous, state preserved." -f $oW.State) -ForegroundColor Red
            exit 1
        }
        if ($lock.Abandoned) {
            Write-Host 'refusing: stale state under an abandoned lock - run stop.cmd first (conservative recovery).' -ForegroundColor Red
            exit 1
        }
        $invS = Get-Q4ProcessInventory
        $susS = Get-Q4SuspectOwn -Inventory $invS
        if (-not $invS.Ok -or $susS.Reason -or $susS.Suspects.Count) {
            Write-Host 'refusing: stale server.state but suspect processes exist (or inventory unreadable) - state preserved:' -ForegroundColor Red
            foreach ($c in $susS.Suspects) { Write-Host ("  pid {0} [{1}] {2}" -f $c.Pid, $c.Name, $(if ($c.ExePath) { $c.ExePath } else { '<unreadable>' })) -ForegroundColor Red }
            Write-Host '  run stop.cmd for the verified teardown, or resolve by hand.' -ForegroundColor Red
            exit 1
        }
        Write-Host '  note: clearing stale server.state (recorded processes provably gone, no suspects)' -ForegroundColor DarkGray
        if (-not (Remove-Q4StateFiles -RunToken $st0.State['run_token'])) {
            Write-Host 'refusing: stale server.state could not be removed - nothing launched.' -ForegroundColor Red
            exit 1
        }
    }

    if (-not (Test-Path -LiteralPath $script:Q4Logs)) { New-Item -ItemType Directory -Force -Path $script:Q4Logs | Out-Null }
    Assert-Q4TreeSafe -WithLogs            # after creating logs dir, before first write
    foreach ($lg in @($outLog, $errLog, $wOutLog, $wErrLog)) {
        $rot = Invoke-Q4LogRotate -Path $lg
        if ($rot -like 'FAILED*') { Write-Host ("  log rotate {0} - this boot overwrites {1}" -f $rot, $lg) -ForegroundColor Yellow }
    }

    # The token goes into state BEFORE the spawn (serve waits for it, bounded): state that
    # exists without run_token can never authorize a boot. owner_pid/owner_ticks record
    # the REAL launcher (this start.ps1 process, handle-based ticks); serve verifies its
    # own PID, its own ticks, its live parent, and that this owner is still alive.
    $state = @{ run_token = $runToken; owner_pid = [int]$PID; owner_ticks = (Get-Q4SelfTicks);
                serve_pid = 0; serve_ticks = [long]0; server_pid = 0; server_ticks = [long]0;
                exe = $script:Q4Exe; port = $Port; bind = $PollHost; model_dir = $script:Q4Models
                started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    Write-Q4State $state

    # ---- handle hygiene BEFORE the spawn: this script's own std handles (pipes when
    #      output is captured, e.g. Run2/WSL) are inheritable; a long-lived wrapper that
    #      inherits them keeps the capture pipe open after start exits, hanging the
    #      caller forever. Clear the inherit flag (writes here still work). Measured:
    #      Start-Process/.NET redirection STILL leaks the capture pipe to the child even
    #      after this, so the wrapper is spawned with explicit file std-handles below.
    if (-not ('Q4.Q4HandleHygiene' -as [type])) {
        Invoke-Q4CompileScoped {
        Add-Type -Name Q4HandleHygiene -Namespace Q4 -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
[DllImport("kernel32.dll")] public static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags);
public static void ClearInherit() {
    foreach (int n in new int[] { -10, -11, -12 }) {
        IntPtr h = GetStdHandle(n);
        if (h != IntPtr.Zero && h != new IntPtr(-1)) SetHandleInformation(h, 1, 0);
    }
}
'@
        }
    }
    [Q4.Q4HandleHygiene]::ClearInherit()

    # ---- spawn the wrapper with an EXPLICIT inherit-handle list (CreateProcess +
    #      PROC_THREAD_ATTRIBUTE_HANDLE_LIST): the child inherits ONLY its two logs +
    #      NUL stdin, never the caller's capture pipe (which would outlive start and
    #      hang a capturing parent forever - measured with Start-Process/.NET redirect).
    #      PID + creation ticks come from the real process handle; no CIM fallback.
    if (-not ('Q4.Q4Spawn' -as [type])) {
        Invoke-Q4CompileScoped {
        Add-Type -Name Q4Spawn -Namespace Q4 -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
public static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFOEX si, out PROCESS_INFORMATION pi);
[DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
public static extern IntPtr CreateFileW(string path, uint access, uint share, ref SECURITY_ATTRIBUTES sa, uint disp, uint flags, IntPtr templ);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool SetFilePointerEx(IntPtr h, long d, IntPtr o, uint m);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool GetProcessTimes(IntPtr h, out long c, out long e, out long k, out long u);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attr, IntPtr val, IntPtr cb, IntPtr prev, IntPtr ret);
[DllImport("kernel32.dll", SetLastError=true)] public static extern void DeleteProcThreadAttributeList(IntPtr list);
[StructLayout(LayoutKind.Sequential)] public struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr sd; public bool inherit; }
[StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] public struct STARTUPINFO { public int cb; public string r1,r2,r3; public int x,y,xs,ys,xc,yc,fa; public uint flags; public short sw,cb2; public IntPtr r4,hi,ho,he; }
[StructLayout(LayoutKind.Sequential)] public struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }
[StructLayout(LayoutKind.Sequential)] public struct PROCESS_INFORMATION { public IntPtr hp,ht; public uint pid,tid; }
static IntPtr Log(string path, bool read) {
    var sa = new SECURITY_ATTRIBUTES(); sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES)); sa.inherit = true;
    IntPtr h = CreateFileW(path, read ? 0x80000000u : 0x40000000u, 3u, ref sa, 4u, 0x80u, IntPtr.Zero);
    if (h == IntPtr.Zero || h == new IntPtr(-1)) return IntPtr.Zero;
    if (!read) SetFilePointerEx(h, 0, IntPtr.Zero, 2u);
    return h;
}
// returns win32 error (0 ok); outs pid + creation ticks (DateTime UTC ticks) from the handle
public static int Spawn(string exe, string cmd, string cwd, string outLog, string errLog, out int pid, out long ticks) {
    pid = 0; ticks = 0;
    IntPtr ho = Log(outLog, false), he = Log(errLog, false), hi = Log("NUL", true);
    if (ho == IntPtr.Zero || he == IntPtr.Zero || hi == IntPtr.Zero) { if(ho!=IntPtr.Zero)CloseHandle(ho); if(he!=IntPtr.Zero)CloseHandle(he); if(hi!=IntPtr.Zero)CloseHandle(hi); return Marshal.GetLastWin32Error(); }
    IntPtr size = IntPtr.Zero;
    InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
    IntPtr list = Marshal.AllocHGlobal(size);
    int err = 0;
    if (!InitializeProcThreadAttributeList(list, 1, 0, ref size)) { err = Marshal.GetLastWin32Error(); Marshal.FreeHGlobal(list); CloseHandle(ho);CloseHandle(he);CloseHandle(hi); return err; }
    IntPtr[] handles = new IntPtr[] { hi, ho, he };
    GCHandle gh = GCHandle.Alloc(handles, GCHandleType.Pinned);
    // PROC_THREAD_ATTRIBUTE_HANDLE_LIST = 0x00020002: inherit ONLY these handles
    if (!UpdateProcThreadAttribute(list, 0, new IntPtr(0x00020002), gh.AddrOfPinnedObject(), new IntPtr(3 * IntPtr.Size), IntPtr.Zero, IntPtr.Zero)) {
        err = Marshal.GetLastWin32Error(); gh.Free(); DeleteProcThreadAttributeList(list); Marshal.FreeHGlobal(list); CloseHandle(ho);CloseHandle(he);CloseHandle(hi); return err;
    }
    var si = new STARTUPINFOEX();
    si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
    si.StartupInfo.flags = 0x100u; si.StartupInfo.hi = hi; si.StartupInfo.ho = ho; si.StartupInfo.he = he;
    si.lpAttributeList = list;
    PROCESS_INFORMATION pi;
    // EXTENDED_STARTUPINFO_PRESENT(0x80000) | CREATE_NO_WINDOW(0x8000000)
    bool ok = CreateProcessW(exe, cmd, IntPtr.Zero, IntPtr.Zero, true, 0x08080000u, IntPtr.Zero, cwd, ref si, out pi);
    err = Marshal.GetLastWin32Error();
    gh.Free(); DeleteProcThreadAttributeList(list); Marshal.FreeHGlobal(list);
    CloseHandle(ho); CloseHandle(he); CloseHandle(hi);
    if (!ok) return err == 0 ? -1 : err;
    long c,e,k,u;
    if (GetProcessTimes(pi.hp, out c, out e, out k, out u)) ticks = c + 504911232000000000L;
    pid = (int)pi.pid;
    CloseHandle(pi.ht); CloseHandle(pi.hp);
    return 0;
}
'@
        }
    }
    $self = Get-Q4SelfShell
    # CreateProcessW needs a resolvable application path (it does not PATH-search lpApplicationName)
    $selfExe = $self
    if ($env:OS -eq 'Windows_NT') {
        $gc = Get-Command $self -ErrorAction SilentlyContinue
        if ($gc -and $gc.Source) { $selfExe = $gc.Source }
    }
    $cmdLine = '"' + $selfExe + '" -NoProfile -NonInteractive'
    if ($env:OS -eq 'Windows_NT') { $cmdLine += ' -ExecutionPolicy Bypass' }
    $cmdLine += ' -File "' + $servePs1 + '"'
    foreach ($item in $forward) { $cmdLine += ' ' + $item }
    $cmdLine += ' -RunToken ' + $runToken
    $wPid = 0; $wTicks = [long]0
    # Wrapper cwd = the selected track's exe dir (default b12973 dir == $script:Q4Bin, unchanged).
    $spawnErr = [Q4.Q4Spawn]::Spawn($selfExe, $cmdLine, $script:Q4ExeDir, $wOutLog, $wErrLog, [ref]$wPid, [ref]$wTicks)
    if ($spawnErr -ne 0 -or $wPid -le 0 -or $wTicks -le 0) {
        Write-Host ("launch failed: wrapper CreateProcess win32={0} - nothing published." -f $spawnErr) -ForegroundColor Red
        Remove-Q4StateFiles -RunToken $runToken | Out-Null
        exit 1
    }
    $childId = $wPid
    $serveTicks = $wTicks   # from the held process handle (full precision)

    # complete the wrapper identity under the SAME mutex hold (serve's self-check needs it)
    $state['serve_pid'] = $childId; $state['serve_ticks'] = $serveTicks
    Set-Content -LiteralPath $script:Q4PidFile -Value $childId
    Write-Q4State $state
    Write-Host ("launched wrapper PID {0}  logs {1}" -f $childId, $script:Q4Logs)
} finally {
    Exit-Q4Mutex $lock
}

# ---- failure cleanup: the unified verified teardown WITHOUT -Graceful: kill now ----
# Re-acquires the mutex, reloads state, acts ONLY while it still identifies this launch.
function Invoke-Q4FailureCleanup {
    $l2 = Enter-Q4Mutex -TimeoutMs 10000
    if (-not $l2.Held) {
        Write-Host 'cleanup SKIPPED: could not take the start/stop mutex - resolve by hand (stop.cmd, check.cmd)' -ForegroundColor Red
        return
    }
    try {
        $rd = Read-Q4State
        if ($rd.Status -ne 'ok' -or $rd.State['run_token'] -ne $runToken -or [int]$rd.State['serve_pid'] -ne [int]$childId) {
            Write-Host 'cleanup SKIPPED: server.state no longer identifies this launch (a newer run owns it, or it was' -ForegroundColor Red
            Write-Host '  resolved by hand) - its state and processes were NOT touched.' -ForegroundColor Red
            return
        }
        $t = Invoke-Q4VerifiedTeardown -State $rd.State
        foreach ($m in $t.Stopped) { Write-Host ("  cleaned: " + $m) -ForegroundColor DarkGray }
        if ($t.Result -eq 'clean') {
            if (Remove-Q4StateFiles -RunToken $runToken) { Write-Host '  state removed (tree provably gone)' -ForegroundColor DarkGray }
            else { Write-Host '  WARNING: teardown clean but state file removal failed - resolve by hand' -ForegroundColor Yellow }
        } else {
            foreach ($m in $t.Reasons) { Write-Host ("  " + $t.Result.ToUpper() + ": " + $m) -ForegroundColor Red }
            Write-Host '  state PRESERVED - stop.cmd re-verifies under the same lock once the ambiguity resolves.' -ForegroundColor Red
        }
    } finally { Exit-Q4Mutex $l2 }
}

# ---- wait for readiness -----------------------------------------------------
$deadline = (Get-Date).AddSeconds($TimeoutSec)
$startAt = Get-Date
$ready = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 3
    $elapsed = [int]((Get-Date) - $startAt).TotalSeconds
    $o = Open-Q4Process ([int]$childId) ([long]$serveTicks)
    if ($o.Proc) { $o.Proc.Dispose() }
    if ($o.State -eq 'gone' -or $o.State -eq 'reused') {
        Write-Host "wrapper exited early - last log lines:" -ForegroundColor Red
        Tail @($errLog, $outLog, $wErrLog, $wOutLog) 8 | ForEach-Object { Write-Host ('  ' + (Trunc $_ 170)) }
        Invoke-Q4FailureCleanup
        exit 1
    }
    # 'unreadable' is ambiguous: do NOT declare exit; the deadline + locked cleanup decide.
    if (((Tail @($errLog, $outLog) 30) -join ' ') -match
        'out of memory|failed to allocate|SIGABRT|Segmentation|std::bad_alloc') {
        Write-Host "allocation failure in the log - last lines:" -ForegroundColor Red
        Tail @($errLog, $outLog) 10 | ForEach-Object { Write-Host ('  ' + (Trunc $_ 170)) }
        Invoke-Q4FailureCleanup
        exit 1
    }
    $h = Get-Q4Health -Host_ $PollHost -Port $Port
    Write-Host ('  [{0,4} s / {1} s] health={2}  log: {3}' -f $elapsed, $TimeoutSec, $(if ($h) { Trunc $h 60 } else { 'no-answer' }), (Trunc (Get-Content $errLog -Tail 1 -ErrorAction SilentlyContinue) 110))
    if ($h -and ($h -like '*"ok"*' -or $h -like '*health_not_supported*')) {
        # Health alone proves nothing: the listener must be the RECORDED native server
        # (published by serve under the mutex before resume), re-verified live here.
        $l3 = Enter-Q4Mutex -TimeoutMs 10000
        if (-not $l3.Held) {
            Write-Host 'NOT READY: could not take the start/stop mutex to verify the listener - the boot is UP' -ForegroundColor Red
            Write-Host '  but unverified; stop it via stop.cmd once the lock frees.' -ForegroundColor Red
            exit 1
        }
        try {
            $rd = Read-Q4State
            if ($rd.Status -ne 'ok' -or $rd.State['run_token'] -ne $runToken -or [int]$rd.State['serve_pid'] -ne [int]$childId) {
                Write-Host 'NOT READY: server.state was replaced during the boot - recording NOTHING over it,' -ForegroundColor Red
                Write-Host '  touching nothing of the newer run. Our processes are left for stop.cmd / manual resolution.' -ForegroundColor Red
                exit 1
            }
            $recPid = [int]$rd.State['server_pid']
            $po = Get-Q4PortOwners -Port $Port -Tries 5
            if (-not $po.Ok) {
                Write-Host ("NOT READY: port {0} state unreadable ({1}) - cannot verify the listener;" -f $Port, $po.Reason) -ForegroundColor Red
                Write-Host '  leaving everything running; resolve by hand, then stop.cmd.' -ForegroundColor Red
                exit 1
            }
            $owners = @($po.Owners)
            $okListener = ($recPid -gt 0 -and $owners.Count -eq 1 -and [int]$owners[0] -eq $recPid)
            if ($okListener) {
                $so = Open-Q4Process $recPid ([long]$rd.State['server_ticks'])
                if ($so.Proc) { $so.Proc.Dispose() }
                $ci = Get-Q4ProcInfo $recPid
                $par = Test-Q4DescendantOf $recPid ([int]$childId)
                $okListener = ($so.State -eq 'ok' -and $ci.Status -eq 'ok' -and $ci.Info.Name -eq 'llama-server.exe' -and
                    (Test-Q4PathUnderRoot ("" + $ci.Info.ExecutablePath)) -and
                    (Test-Q4ServingArgv ("" + $ci.Info.CommandLine) $Port) -and $par -eq 'yes')
            }
            if (-not $okListener) {
                Write-Host ("NOT READY: port {0} answers, but its listener is not this deployment's recorded, verified server." -f $Port) -ForegroundColor Red
                foreach ($x in $owners) {
                    $c = Get-Q4ProcInfo ([int]$x)
                    Write-Host ("  listener pid {0}  {1}" -f $x, $(if ($c.Status -eq 'ok' -and $c.Info.ExecutablePath) { $c.Info.ExecutablePath } else { '<unreadable>' })) -ForegroundColor Red
                }
                Write-Host '  leaving everything running; resolve the port owner by hand, then stop.cmd.' -ForegroundColor Red
                exit 1
            }
        } finally { Exit-Q4Mutex $l3 }
        $ready = $true
        break
    }
}
if ($ready) {
    Write-Host 'ready: health answered and the listener is the recorded, verified server'
    Write-Host ("  baseUrl : http://{0}:{1}/v1   model id: {2}" -f $PollHost, $Port, $script:Q4Alias)
    Write-Host ("  logs    : {0}" -f $script:Q4Logs)
    Write-Host '  NOTE: every parameter in the boot record is INITIAL and UNVALIDATED (README.md).' -ForegroundColor Yellow
    exit 0
}
Write-Host "NOT READY after ${TimeoutSec}s - last log lines:" -ForegroundColor Red
Tail @($errLog, $outLog, $wErrLog, $wOutLog) 8 | ForEach-Object { Write-Host ('  ' + (Trunc $_ 170)) }
Invoke-Q4FailureCleanup
exit 1
