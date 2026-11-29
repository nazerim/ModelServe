<#
  stop.ps1  -  stop the native server gracefully (CTRL_BREAK) and show that VRAM came back.

  Run it through the wrapper (AllSigned refuses a bare .\stop.ps1):
      stop.cmd                # stop the serving llama-server, then its Launcher, then serve.ps1
      stop.cmd -VerifyOnly    # change nothing, just report what holds GPU memory
      stop.cmd -Force         # no CTRL_BREAK window: kill the serving server first, then the wrapper

  Identity: start.ps1 writes server.state with creation times. serve.ps1 and Launcher must still
  match. Any other process (a serving server not recorded, or a probe) is trusted only after its
  handle is open AND, on that handle: the creation time equals the snapshot's, the image and argv
  match, and its parent chain leads to a verified root with parents created before children.
  Order: a boot with no Launcher yet has its wrapper killed first, so no Launcher can appear after.
  The serving server gets CTRL_BREAK and the full 300 s window before any Launcher or wrapper dies.
  Success is reported only when no verified or descendant process is left.
#>
[CmdletBinding()]
param(
    [switch]$VerifyOnly,
    [switch]$Force
)

. (Join-Path $PSScriptRoot 'config.ps1')

function Show-GpuApps {
    $q = & nvidia-smi.exe --query-compute-apps=pid,process_name,used_memory --format=csv,noheader 2>$null
    if ($q) { $q | ForEach-Object { Write-Host ("  " + $_) } } else { Write-Host "  (no compute processes on either GPU)" }
}
function Show-GpuState {
    Write-Host "GPU compute processes after stop:"
    Show-GpuApps
    & nvidia-smi.exe --query-gpu=name,memory.used,memory.free,power.limit --format=csv,noheader 2>$null |
        ForEach-Object { Write-Host ("  " + $_) }
}

if ($VerifyOnly) { Write-Host "GPU compute processes:"; Show-GpuApps; exit 0 }

$st = Read-MSState
if (-not $st) {
    if (Test-Path -LiteralPath $script:MSPidFile) {
        Write-Host ("refusing: {0} exists but {1} does not, so nothing can be verified. Nothing was signalled." -f $script:MSPidFile, $script:MSState) -ForegroundColor Red
        Write-Host '  If that PID is a server you started, stop it by hand, then delete server.pid.' -ForegroundColor Red
        exit 1
    }
    Write-Host 'not running (no server.state)'
    Show-GpuState
    exit 0
}

function Hold-Recorded([string]$name) {
    if (-not $st[$name + '_pid']) { return $null }
    $o = Open-MSProcess ([int]$st[$name + '_pid']) ([long]$st[$name + '_ticks'])
    return [pscustomobject]@{ Name = $name; Pid = [int]$st[$name + '_pid']; State = $o.State; Proc = $o.Proc }
}

# Trust a process only on its HELD handle. The snapshot is a hint; the handle is the proof.
# Returns the Process (caller disposes) or $null.
function Confirm-Candidate {
    param([int]$ProcId, $Snap, [string]$Exe, [bool]$Serving, [object[]]$Roots)
    $p = $null
    try { $p = [System.Diagnostics.Process]::GetProcessById($ProcId) } catch { return $null }
    $ok = $false
    try {
        if (-not $p.HasExited) {
            $c = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcId" -ErrorAction SilentlyContinue
            if ($c -and $Snap -and ($c.CreationDate -eq $Snap.CreationDate) -and $c.ExecutablePath -and
                ($c.ExecutablePath -ieq $Exe) -and ((Test-MSServingArgv $c.CommandLine) -eq $Serving)) {
                $cur = $c
                for ($i = 0; $i -lt 8; $i++) {
                    $pp = [int]$cur.ParentProcessId
                    if (@($Roots | Where-Object { $_.Pid -eq $pp }).Count) {
                        $rc = Get-CimInstance Win32_Process -Filter "ProcessId=$pp" -ErrorAction SilentlyContinue
                        $ok = [bool]($rc -and ($rc.CreationDate -le $cur.CreationDate))
                        break
                    }
                    $pc = Get-CimInstance Win32_Process -Filter "ProcessId=$pp" -ErrorAction SilentlyContinue
                    if (-not $pc -or ($pc.CreationDate -gt $cur.CreationDate)) { break }
                    $cur = $pc
                }
            }
        }
    } catch { $ok = $false }
    if ($ok) { return $p }
    $p.Dispose()
    return $null
}

# Every confirmed candidate under the roots: [pscustomobject]{ Pid; Proc }.
function Find-Confirmed {
    param([object[]]$Roots, [string]$Exe, [bool]$Serving)
    $out = @()
    if (-not $Roots.Count) { return $out }
    $snaps = Get-MSDescendants -Roots @($Roots | ForEach-Object { $_.Pid })
    foreach ($s in $snaps) {
        if (-not $s.ExecutablePath -or ($s.ExecutablePath -ine $Exe)) { continue }
        if ((Test-MSServingArgv $s.CommandLine) -ne $Serving) { continue }
        $p = Confirm-Candidate -ProcId ([int]$s.ProcessId) -Snap $s -Exe $Exe -Serving $Serving -Roots $Roots
        if ($p) { $out += [pscustomobject]@{ Pid = [int]$s.ProcessId; Proc = $p } }
    }
    return $out
}

$refused = @()
$notes = @()
$stopped = @()
$exe = $st['exe']
$serveE = Hold-Recorded 'serve'
$launcherE = Hold-Recorded 'launcher'
$recE = Hold-Recorded 'server'
foreach ($e in @($serveE, $launcherE, $recE)) {
    if ($e -and $e.State -eq 'reused') { $refused += ("{0} pid {1}: creation time differs from server.state - not ours, not touched" -f $e.Name, $e.Pid) }
}
if ($launcherE -and $launcherE.State -eq 'ok') {
    $c = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $launcherE.Pid) -ErrorAction SilentlyContinue
    if (-not $c -or $c.Name -ne 'Launcher.exe') { $launcherE.State = 'mismatch'; $refused += ("launcher pid {0}: image is not Launcher.exe - not touched" -f $launcherE.Pid) }
}
if ($serveE -and $serveE.State -eq 'ok') {
    $c = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $serveE.Pid) -ErrorAction SilentlyContinue
    if (-not $c -or $c.CommandLine -notlike '*serve.ps1*') { $serveE.State = 'mismatch'; $refused += ("serve pid {0}: not a serve.ps1 - not touched" -f $serveE.Pid) }
}
$liveRoots = { param($e) if ($e -and $e.State -eq 'ok' -and -not $e.Proc.HasExited) { $true } else { $false } }

# ---- A. no Launcher in the state: adopt a live one BEFORE killing anything, else kill the wrapper and rescan. ----
# The wrapper's start time comes from its HELD handle (a CIM query for a dead wrapper returns nothing).
# Adoption: a Launcher whose parent is the wrapper PID, created after it, running our Launcher.exe.
$ourLauncher = Join-Path $PSScriptRoot 'Launcher.exe'
function Adopt-Launcher {
    param([int]$ServePid, $ServeStart)
    foreach ($l in @(Get-CimInstance Win32_Process -Filter ("ParentProcessId={0}" -f $ServePid) -ErrorAction SilentlyContinue)) {
        if ($l.Name -ne 'Launcher.exe' -or -not $l.ExecutablePath -or ($l.ExecutablePath -ine $ourLauncher)) { continue }
        $p = $null
        try { $p = [System.Diagnostics.Process]::GetProcessById([int]$l.ProcessId) } catch { }
        if (-not $p) { continue }
        # On the held handle: still our image, still a child of the wrapper, created after it.
        $c = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $l.ProcessId) -ErrorAction SilentlyContinue
        if ($c -and -not $p.HasExited -and ([int]$c.ParentProcessId -eq $ServePid) -and ($c.ExecutablePath -ieq $ourLauncher) -and
            ($c.CreationDate -ge $ServeStart.AddSeconds(-1))) {
            return [pscustomobject]@{ Name = 'launcher'; Pid = [int]$l.ProcessId; State = 'ok'; Proc = $p }
        }
        $p.Dispose()
    }
    return $null
}
$serveStart = $null
if (& $liveRoots $serveE) { $serveStart = $serveE.Proc.StartTime }
if (-not (& $liveRoots $launcherE) -and $serveStart) {
    $pre = Adopt-Launcher -ServePid $serveE.Pid -ServeStart $serveStart
    if ($pre) { $launcherE = $pre; $notes += ("a live Launcher ({0}) was not in server.state: adopted, stopped server-first" -f $pre.Pid) }
}
if (-not (& $liveRoots $launcherE) -and (& $liveRoots $serveE)) {
    # Probes under the wrapper go first: once the wrapper is dead it is no longer a root we can confirm.
    foreach ($pr in @(Find-Confirmed -Roots @($serveE) -Exe $exe -Serving $false)) {
        try { $pr.Proc.Kill(); $pr.Proc.WaitForExit(5000) | Out-Null; $stopped += ("probe pid {0}" -f $pr.Pid) } catch { }
        $pr.Proc.Dispose()
    }
    try { $serveE.Proc.Kill(); $serveE.Proc.WaitForExit(5000) | Out-Null; $stopped += ("serve.ps1 pid {0} (killed before any Launcher existed)" -f $serveE.Pid) } catch { }
    # A Launcher spawned just before the kill: rescan by parent PID from the snapshot (the wrapper may be dead).
    if ($serveStart) {
        $late = Adopt-Launcher -ServePid $serveE.Pid -ServeStart $serveStart
        if ($late) { $launcherE = $late; $notes += ("a Launcher ({0}) appeared just before the wrapper died: adopted" -f $late.Pid) }
    }
}
$serveDead = -not (& $liveRoots $serveE)

# ---- B. find the serving server under the verified tree, with a bounded wait for a late one. ----
$recServing = $false
if ($recE -and $recE.State -eq 'ok') {
    $c = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $recE.Pid) -ErrorAction SilentlyContinue
    if ($c -and $c.ExecutablePath -ieq $exe -and (Test-MSServingArgv $c.CommandLine)) { $recServing = $true }
    else { $notes += ("recorded server pid {0} is not a serving process (stale entry, e.g. a probe): not signalled" -f $recE.Pid); $recE.State = 'stale' }
}
$server = $null
$deadline = (Get-Date).AddSeconds(20)
while ($true) {
    $roots = @(@($serveE, $launcherE) | Where-Object { & $liveRoots $_ })
    $found = @(Find-Confirmed -Roots $roots -Exe $exe -Serving $true)
    if ($recServing -and $recE -and -not $recE.Proc.HasExited) { $found = @([pscustomobject]@{ Pid = $recE.Pid; Proc = $recE.Proc }) + $found }
    $uniq = @($found | Sort-Object Pid -Unique)
    if ($uniq.Count -gt 1) { $refused += ("more than one serving process under our tree: {0} - not touching" -f (($uniq | ForEach-Object { $_.Pid }) -join ',')); $uniq | ForEach-Object { if ($_.Proc) { $_.Proc.Dispose() } }; break }
    if ($uniq.Count -eq 1) { $server = $uniq[0]; break }
    $launcherLive = (& $liveRoots $launcherE)
    if (-not $launcherLive -or (Get-Date) -gt $deadline) { break }   # no Launcher, or no server in 20 s
    Start-Sleep -Seconds 1
}

# ---- C. graceful stop of the serving server: CTRL_BREAK, then the full window. ----
if ($server) {
    if (-not $Force) {
        Write-Host ("Attempting graceful CTRL_BREAK shutdown of verified serving PID {0}..." -f $server.Pid) -ForegroundColor Cyan
        $launcher = Join-Path $PSScriptRoot 'Launcher.exe'
        if (Test-Path $launcher) {
            & $launcher stop $server.Pid | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-Host ("  Launcher.exe stop failed (exit {0}); waiting out the window anyway" -f $LASTEXITCODE) -ForegroundColor Yellow }
        } else { Write-Host ("  Launcher.exe not found at {0}; waiting out the window anyway" -f $launcher) -ForegroundColor Yellow }
        if ($server.Proc.WaitForExit(300000)) { Write-Host ("  PID {0} exited gracefully" -f $server.Pid) -ForegroundColor Green }
        else { Write-Host '  serving server did not exit within 300 s; killing that verified process' -ForegroundColor Yellow }
    }
    if (-not $server.Proc.HasExited) { try { $server.Proc.Kill(); $server.Proc.WaitForExit(5000) | Out-Null; $stopped += ("server pid {0}" -f $server.Pid) } catch { } }
}

# ---- D. probes under the tree serve nothing: kill them, each confirmed on its handle. ----
$roots = @(@($serveE, $launcherE) | Where-Object { & $liveRoots $_ })
foreach ($pr in @(Find-Confirmed -Roots $roots -Exe $exe -Serving $false)) {
    try { $pr.Proc.Kill(); $pr.Proc.WaitForExit(5000) | Out-Null; $stopped += ("probe pid {0}" -f $pr.Pid) } catch { }
    $pr.Proc.Dispose()
}

# ---- E. Launcher, then serve.ps1: only once any server is gone. A server-less Launcher is killed now. ----
$serverGone = (-not $server) -or $server.Proc.HasExited
if ($serverGone) {
    foreach ($e in @($launcherE, $serveE)) {
        if (-not (& $liveRoots $e)) { continue }
        if ($server -and $e.Name -eq 'launcher' -and $e.Proc.WaitForExit(15000)) { continue }
        try { $e.Proc.Kill(); $e.Proc.WaitForExit(5000) | Out-Null; $stopped += ("{0} pid {1}" -f $e.Name, $e.Pid) } catch { }
    }
} else {
    $refused += 'serving server still alive: Launcher and serve.ps1 left running on purpose'
}

# ---- F. fail closed: anything verified, or any descendant of the tree, still running is a failure. ----
$alive = @()
foreach ($e in @($serveE, $launcherE, $server)) {
    if ($e -and $e.Proc -and -not $e.Proc.HasExited) { $alive += ('{0} pid {1}' -f $e.Name, $e.Pid) }
}
$treePids = @(@($serveE, $launcherE) | Where-Object { $_ } | ForEach-Object { $_.Pid })
if ($treePids.Count) {
    $left = @(Get-MSDescendants -Roots $treePids | Where-Object { $_.Name -in @('standin.exe', 'llama-server.exe') -or $_.Name -eq 'Launcher.exe' })
    foreach ($l in $left) { $alive += ('descendant {0} pid {1}' -f $l.Name, $l.ProcessId) }
}
if ($stopped.Count) { Write-Host ("stopped: " + ($stopped -join ', ')) }
foreach ($n in $notes) { Write-Host ("note: " + $n) -ForegroundColor DarkGray }
foreach ($e in @($serveE, $launcherE, $recE, $server)) { if ($e -and $e.Proc) { try { $e.Proc.Dispose() } catch { } } }

if ($refused.Count) {
    Write-Host 'REFUSED or LEFT ALONE:' -ForegroundColor Red
    $refused | ForEach-Object { Write-Host ("  " + $_) -ForegroundColor Red }
}
if ($alive.Count) {
    Write-Host ('STOP INCOMPLETE - still running (could not stop): ' + ($alive -join ', ')) -ForegroundColor Red
}

# state and pid file go only when nothing is alive and nothing was refused.
if (-not $refused.Count -and -not $alive.Count) {
    Remove-Item -LiteralPath $script:MSState, $script:MSPidFile -Force -ErrorAction SilentlyContinue
} else {
    Write-Host ("kept {0} and {1} for the next look" -f $script:MSState, $script:MSPidFile) -ForegroundColor DarkGray
}

Show-GpuState
if ($refused.Count -or $alive.Count) { exit 1 }
exit 0
