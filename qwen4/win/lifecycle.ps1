<#
  qwen4/win/lifecycle.ps1  -  shared lifecycle core for the ISOLATED Qwen4 deployment.
  Dot-sourced AFTER config.ps1 by start.ps1, stop.ps1, serve.ps1, install.ps1.

  One protocol, used by every lifecycle decision:
    * ONE shared mutex (Enter-Q4Mutex / Exit-Q4Mutex in config.ps1). An abandoned mutex
      is OWNED, flagged, and recovered conservatively - never a failed wait, never left
      unreleased.
    * STRICT inventories: a failed CIM query is ambiguous, never "no processes".
    * server.state is schema-checked (sentinel v1); corrupt/legacy/unreadable state is
      preserved and every writer refuses - nothing is ever overwritten blindly.
    * Native launch is serialized: Q4Launch.exe creates the server SUSPENDED in a
      kill-on-close job, publishes PID+ticks from the real handle, and resumes only on
      the wrapper's event - set AFTER serve.ps1 recorded the identity in server.state
      UNDER the mutex. A stop can never race an unrecorded native process, and a dead
      wrapper/helper means the KERNEL kills the child (no orphans, no inferred kills).
    * Invoke-Q4VerifiedTeardown is the SINGLE fail-closed stop/cleanup implementation
      used by stop.cmd AND start's failure path: exact PID+ticks+image+argv+parentage
      before any signal, confirmed waits, state preserved on any ambiguity.
#>

# The directory these scripts run from. In production it IS <root>\win; under the test
# harness the scripts may run from a copied tree while QWEN4_ROOT points at the fixture
# root - wrapper/serve identity must accept EITHER (PID+ticks+parentage remain the anchors).
$script:Q4ScriptDir = $PSScriptRoot

# ---- prelaunch gates (shared by start and serve's under-lock recheck) ----------
# Returns an array of refusal reasons (empty = pass). STRICT: an unreadable process
# inventory is a refusal, never a clean scan. -ExcludeToken/-ExcludeServePid exclude
# THIS launch's own recorded processes (self) from the coexistence scan - used by
# serve.ps1's recheck so a launch never blocks on itself; start passes no exclusion.
function Get-Q4PrelaunchRefusals {
    param([int]$Port, [switch]$SkipGpuCheck, [switch]$NoGpu,
          [string]$ExcludeToken = '', [int]$ExcludeServePid = 0)
    $f = @()
    $inv = Get-Q4ProcessInventory
    $live = @(Get-Q4RunningLlamaServers -Inventory $inv)   # seam may answer even if CIM failed
    if (-not $inv.Ok -and -not $env:QWEN4_TEST_FAKE_LLAMA) {
        $f += ("process inventory unreadable ({0}) - cannot prove coexistence; failing closed" -f $inv.Reason)
        return $f
    }
    $stx = Read-Q4State
    $ownServerPid = 0
    if ($ExcludeToken -and $stx.Status -eq 'ok' -and $stx.State['run_token'] -eq $ExcludeToken) {
        $ownServerPid = [int]$stx.State['server_pid']
    }
    if ($live.Ok) {
        foreach ($l in $live.Procs) {
            if ($ownServerPid -and [int]$l.Pid -eq $ownServerPid) { continue }   # self, recorded
            # pid + image path ONLY: foreign command lines may carry anything, never echoed.
            $f += ("llama-server already running: pid {0}  {1} (this deployment never stacks, production included)" -f `
                $l.Pid, $(if ($l.ExePath) { $l.ExePath } else { '<unreadable path>' }))
        }
        if ($f.Count) { $f += '  stop the owner you recognize (C:\ModelServe\win\stop.cmd for production) or do not start.' }
    }
    $po = Get-Q4PortOwners -Port $Port
    if (-not $po.Ok) { $f += ("port {0} state unreadable ({1}) - cannot prove it is free; failing closed" -f $Port, $po.Reason) }
    elseif ($po.Owners.Count) { $f += ("port {0} is already listening (pid {1}) - not ours to take" -f $Port, ($po.Owners -join ',')) }
    if ($stx.Status -eq 'ok' -and [int]$stx.State['serve_pid'] -gt 0) {
        $isSelf = ($ExcludeToken -and $stx.State['run_token'] -eq $ExcludeToken -and [int]$stx.State['serve_pid'] -eq $ExcludeServePid)
        if (-not $isSelf) {
            $o = Open-Q4Process ([int]$stx.State['serve_pid']) ([long]$stx.State['serve_ticks'])
            if ($o.Proc) { $o.Proc.Dispose() }
            if ($o.State -eq 'ok') { $f += ("a qwen4 boot is already recorded running (pid {0}, server.state)" -f $stx.State['serve_pid']) }
            elseif ($o.State -eq 'unreadable') { $f += ("recorded wrapper pid {0} identity unreadable - ambiguous, failing closed" -f $stx.State['serve_pid']) }
        }
    }
    if (-not $NoGpu) {
        $gpu = Get-Q4GpuFreeMiB
        if ($SkipGpuCheck) {
            if ($null -eq $gpu) { Write-Host 'WARNING: GPU free-memory check unavailable and -SkipGpuCheck given - booting UNVERIFIED.' -ForegroundColor Yellow }
            else {
                $low = @(); for ($i = 0; $i -lt $gpu.Count; $i++) { if ($gpu[$i] -lt [int]$script:Q4Defaults.GpuFloorMiB) { $low += ("GPU{0}={1}MiB" -f $i, $gpu[$i]) } }
                if ($low.Count) { Write-Host ("WARNING: -SkipGpuCheck overriding the floor: " + ($low -join ' ')) -ForegroundColor Yellow }
            }
        } elseif ($null -eq $gpu) {
            $f += 'cannot read free VRAM (nvidia-smi failed, malformed, or GPU count != expected) - failing closed; -SkipGpuCheck overrides knowingly'
        } else {
            for ($i = 0; $i -lt $gpu.Count; $i++) {
                if ($gpu[$i] -lt [int]$script:Q4Defaults.GpuFloorMiB) {
                    $f += ("GPU {0}: {1} MiB free, below the {2} MiB floor" -f $i, $gpu[$i], $script:Q4Defaults.GpuFloorMiB)
                }
            }
        }
    }
    return $f
}

# ---- compiler temp placement (Add-Type / csc never write outside the exemption) ----
# Scopes the process TEMP/TMP to a unique directory under THIS deployment's root
# (production: C:\ModelServe\qwen4\win; tests: the fixture root under the exempt scratch
# namespace) for the duration of a compile, then restores and removes it. Children are
# spawned OUTSIDE this scope, so the server's own TEMP is unchanged. The suite ALSO sets
# TEMP/TMP process-wide to the exempt scratch, so every test/compiler process inherits it.
function Invoke-Q4CompileScoped {
    param([scriptblock]$Action)
    $dir = Join-Path $script:Q4WinLocal ('compile-tmp-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    $bad = @(Get-Q4ReparseOffenders -Paths @($script:Q4WinLocal, $dir))
    if ($bad.Count) { throw "compile temp destination compromised (reparse/unreadable): $($bad -join ', ')" }
    if (-not (Test-Path -LiteralPath $script:Q4WinLocal)) { New-Item -ItemType Directory -Force -Path $script:Q4WinLocal | Out-Null }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $oldT = $env:TEMP; $oldM = $env:TMP
    $env:TEMP = $dir; $env:TMP = $dir
    try { & $Action }
    finally {
        $env:TEMP = $oldT; $env:TMP = $oldM
        Remove-Item -Recurse -Force -LiteralPath $dir -ErrorAction SilentlyContinue
    }
}

# ---- Q4Launch.exe compilation (fail-closed, hash-marked, atomic install) --------
# Returns '' on success, a refusal reason otherwise. The helper is compiled from the
# Q4Launch.cs beside the scripts with the in-box .NET Framework csc (no downloads).
function Install-Q4Helper {
    param([string]$SourceDir)
    # Normalize to a plain filesystem path: a UNC source dir stringify-resolved via
    # Resolve-Path carries a 'Microsoft.PowerShell.Core\FileSystem::' provider prefix that
    # csc.exe receives literally and rejects (CS2001). Get-Q4PlainPath strips it.
    $src = Get-Q4PlainPath (Join-Path $SourceDir 'Q4Launch.cs')
    if (-not (Test-Path -LiteralPath $src)) { return "Q4Launch.cs missing beside the scripts ($SourceDir)" }
    $hash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
    if ((Test-Path -LiteralPath $script:Q4Helper) -and (Test-Path -LiteralPath $script:Q4HelperHash) -and
        ((Get-Content -LiteralPath $script:Q4HelperHash -Raw -ErrorAction SilentlyContinue) -match $hash)) { return '' }
    if ($env:OS -ne 'Windows_NT') { return 'Q4Launch.exe compilation requires native Windows' }
    $bad = @(Get-Q4ReparseOffenders -Paths @($script:Q4WinLocal, $script:Q4Helper, $script:Q4HelperHash))
    if ($bad.Count) { return ('helper destination compromised (reparse/unreadable): ' + ($bad -join ', ')) }
    if (-not (Test-Path -LiteralPath $script:Q4WinLocal)) { New-Item -ItemType Directory -Force -Path $script:Q4WinLocal | Out-Null }
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc)) { return "csc.exe not found at $csc (.NET Framework x64 required)" }
    $tmpExe = $script:Q4Helper + '.tmp-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $prev = $ErrorActionPreference; $script:ErrorActionPreference = 'Continue'
    try {
        $out = Invoke-Q4CompileScoped { & $csc /nologo /optimize /target:exe "/out:$tmpExe" $src 2>&1 }
        $rc = $LASTEXITCODE
    } finally { $script:ErrorActionPreference = $prev }
    if ($rc -ne 0 -or -not (Test-Path -LiteralPath $tmpExe)) {
        Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
        $lines = @($out | ForEach-Object { "" + $_ }) | Select-Object -First 6
        return ("helper compilation failed (rc=$rc): " + ($lines -join ' / '))
    }
    try {
        if (Test-Path -LiteralPath $script:Q4Helper) { [System.IO.File]::Replace($tmpExe, $script:Q4Helper, [NullString]::Value) }
        else { [System.IO.File]::Move($tmpExe, $script:Q4Helper) }
        Set-Content -LiteralPath $script:Q4HelperHash -Value $hash -Encoding ASCII
    } catch {
        Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
        return ('helper install failed: ' + $_.Exception.Message)
    }
    return ''
}

# ---- launch spec / publication files (sentinel + strict parse, atomic write) ----
function Write-Q4AtomicLines {
    param([string]$Path, [string[]]$Lines)
    $tmp = $Path + '.tmp-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    try {
        Set-Content -LiteralPath $tmp -Value $Lines -Encoding ASCII -ErrorAction Stop
        if (Test-Path -LiteralPath $Path) { [System.IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        else { [System.IO.File]::Move($tmp, $Path) }
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw
    }
}
function Read-Q4LaunchPub {
    param([string]$Path)
    $r = @{ Ok = $false; Pid = 0; Ticks = [long]0; Exe = ''; Reason = '' }
    if (-not (Test-Path -LiteralPath $Path)) { $r.Reason = 'absent'; return $r }
    $lines = $null
    try { $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop) } catch { $r.Reason = 'unreadable'; return $r }
    if ($lines.Count -lt 4 -or ("" + $lines[0]).TrimEnd("`r") -ne '# qwen4 launch pub v1') { $r.Reason = 'sentinel missing'; return $r }
    $h = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $l = ("" + $lines[$i]).TrimEnd("`r")
        if ($l -eq '') { continue }
        if ($l -notmatch '^(pid|ticks|exe)=(.*)$') { $r.Reason = 'malformed line'; return $r }
        if ($h.ContainsKey($matches[1])) { $r.Reason = 'duplicate key'; return $r }
        $h[$matches[1]] = $matches[2]
    }
    $pv = 0; $tv = [long]0
    if (-not $h.ContainsKey('pid') -or -not $h.ContainsKey('ticks') -or -not $h.ContainsKey('exe') -or
        -not [int]::TryParse($h['pid'], [ref]$pv) -or $pv -le 0 -or
        -not [long]::TryParse($h['ticks'], [ref]$tv) -or $tv -le 0 -or $h['exe'] -eq '') {
        $r.Reason = 'incomplete or malformed'; return $r
    }
    $r.Ok = $true; $r.Pid = $pv; $r.Ticks = $tv; $r.Exe = $h['exe']
    return $r
}

# ---- state file removal (ONLY after a provably clean teardown) ------------------
function Remove-Q4StateFiles {
    param([string]$RunToken = '')
    Remove-Item -LiteralPath $script:Q4State, $script:Q4PidFile -Force -ErrorAction SilentlyContinue
    if ($RunToken -and $RunToken -match '^[0-9a-f]{32}$') {
        foreach ($ext in @('spec', 'pub')) {
            $p = Join-Path $script:Q4Logs ("launch-$RunToken.$ext")
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
        }
    }
    return (-not (Test-Path -LiteralPath $script:Q4State))
}

# ---- THE unified fail-closed teardown (stop.cmd AND start failure cleanup) ------
# Caller MUST hold the shared mutex and pass a schema-valid state hashtable.
# Returns @{ Result='clean'|'blocked'|'refused'; Reasons=@(); Stopped=@() }.
#   clean   - every recorded/own process provably gone; caller MAY remove state.
#   blocked - a kill was attempted but not confirmed, or the final scan is ambiguous.
#   refused - identity/parentage/inventory could not be proven; NOTHING was signalled.
# In blocked/refused the state is PRESERVED by the caller. No inferred killing: only
# the recorded server, the recorded wrapper, and descendants provably classified as
# this tree's own helper/serve children are ever signalled, each via a handle whose
# creation ticks were verified first.
function Invoke-Q4VerifiedTeardown {
    param([hashtable]$State)
    $res = @{ Result = 'refused'; Reasons = @(); Stopped = @() }
    $port = [int]$State['port']
    $inv = Get-Q4ProcessInventory
    if (-not $inv.Ok) { $res.Result = 'blocked'; $res.Reasons += ("process inventory unreadable: " + $inv.Reason); return $res }

    $w = Open-Q4Process ([int]$State['serve_pid']) ([long]$State['serve_ticks'])
    $s = Open-Q4Process ([int]$State['server_pid']) ([long]$State['server_ticks'])
    foreach ($pair in @(@('wrapper', $w), @('server', $s))) {
        if ($pair[1].State -eq 'reused') { $res.Reasons += ("{0} pid has been REUSED (creation time differs from server.state) - nothing touched" -f $pair[0]) }
        if ($pair[1].State -eq 'unreadable') { $res.Reasons += ("{0} pid identity UNREADABLE - ambiguous, nothing touched" -f $pair[0]) }
    }
    if ($res.Reasons.Count) { if ($w.Proc) { $w.Proc.Dispose() }; if ($s.Proc) { $s.Proc.Dispose() }; return $res }

    # wrapper: live image + argv + recorded parent must all prove out
    $wrapperOk = ($w.State -eq 'ok')
    if ($wrapperOk) {
        $wi = Get-Q4ProcInfo ([int]$State['serve_pid'])
        if ($wi.Status -ne 'ok') { $wrapperOk = $false; $res.Reasons += 'wrapper identity became unreadable mid-verification - ambiguous' }
        else {
            $c = $wi.Info
            $cmdW = "" + $c.CommandLine
            $fromHere = ($cmdW.IndexOf($script:Q4Root, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        ($cmdW.IndexOf($script:Q4ScriptDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)
            if ($c.Name -ne 'powershell.exe' -or ($cmdW -notmatch 'serve\.ps1') -or -not $fromHere -or
                ([int]$c.ParentProcessId -ne [int]$State['owner_pid'])) {
                $wrapperOk = $false
                $res.Reasons += ("recorded wrapper pid {0} is not our serve.ps1 under this root with the recorded parent - not touched" -f $State['serve_pid'])
            }
        }
    }
    # server: name + under-root image + serving argv on the recorded port + parentage
    $serverOk = ($s.State -eq 'ok')
    if ($serverOk) {
        $si = Get-Q4ProcInfo ([int]$State['server_pid'])
        $par = if ($wrapperOk) { Test-Q4DescendantOf ([int]$State['server_pid']) ([int]$State['serve_pid']) } else { 'no' }
        if ($si.Status -ne 'ok') { $serverOk = $false; $res.Reasons += 'server identity became unreadable mid-verification - ambiguous' }
        else {
            $c = $si.Info
            if ($c.Name -ne 'llama-server.exe' -or -not (Test-Q4PathUnderRoot ("" + $c.ExecutablePath)) -or
                -not (Test-Q4ServingArgv ("" + $c.CommandLine) $port)) {
                $serverOk = $false
                $res.Reasons += ("recorded server pid {0} FAILED live identity re-verification (image/argv) - refusing; wrapper NOT killed" -f $State['server_pid'])
            } elseif ($par -ne 'yes') {
                $serverOk = $false
                $res.Reasons += ("recorded server pid {0} parentage not proven ({1}) - refusing; wrapper NOT killed" -f $State['server_pid'], $par)
            }
        }
    } elseif ($s.State -eq 'gone' -and [int]$State['server_pid'] -gt 0) {
        # recorded server gone: fine, but a LIVE unrecorded server under root still blocks
    }
    if ($res.Reasons.Count) { if ($w.Proc) { $w.Proc.Dispose() }; if ($s.Proc) { $s.Proc.Dispose() }; return $res }
    if ($s.State -eq 'ok' -and -not $serverOk) { if ($w.Proc) { $w.Proc.Dispose() }; $s.Proc.Dispose(); return $res }
    if ($w.State -eq 'ok' -and -not $wrapperOk) { $w.Proc.Dispose(); if ($s.Proc) { $s.Proc.Dispose() }; return $res }

    # unrecorded threats: suspects that are NOT the recorded, verified processes
    $sus = Get-Q4SuspectOwn -Inventory $inv
    if ($sus.Reason) { $res.Result = 'blocked'; $res.Reasons += $sus.Reason; if ($w.Proc) { $w.Proc.Dispose() }; if ($s.Proc) { $s.Proc.Dispose() }; return $res }
    # own descendants of the verified wrapper (helper / serve children) are killable,
    # everything else suspect blocks. Descendant set from the SAME strict snapshot.
    $killable = @()
    if ($wrapperOk) {
        # Edge staleness filter (PID-reuse defense): a child can never be OLDER than its
        # parent. Windows reuses PIDs, so a foreign process created earlier (measured: a
        # NortonUtilitiesUI.exe from the previous day) can carry a ParentProcessId that
        # matches a freshly-reused PID in our tree, and the old parentless walk filed it as
        # our descendant. Using both rows' CreatedTicks from the SAME CIM snapshot, skip the
        # edge only when BOTH are known and the child is strictly older than the parent;
        # equal or missing timestamps keep the current behaviour (the edge is followed).
        $byPid = @{}
        foreach ($c in $inv.Procs) { $byPid[[int]$c.Pid] = $c }
        $desc = @(); $frontier = @([int]$State['serve_pid'])
        for ($d = 0; $d -lt 4 -and $frontier.Count; $d++) {
            $next = @()
            foreach ($c in $inv.Procs) {
                if ($frontier -notcontains $c.ParentPid) { continue }
                $par = $byPid[[int]$c.ParentPid]
                $ct = [long]$c.CreatedTicks
                $pt = $(if ($par) { [long]$par.CreatedTicks } else { [long]0 })
                if ($ct -gt 0 -and $pt -gt 0 -and $ct -lt $pt) { continue }   # stale edge: child strictly older than parent
                $desc += $c; $next += $c.Pid
            }
            $frontier = $next
        }
        $desc = @($desc | Where-Object { $_.Pid -ne [int]$State['server_pid'] })
        $ver = Get-Q4DescendantVerdict -Procs $desc -RootPath $script:Q4Root
        if ($ver.Block) {
            $res.Reasons += $ver.Reasons
            if ($w.Proc) { $w.Proc.Dispose() }; if ($s.Proc) { $s.Proc.Dispose() }
            return $res
        }
        $killable = @($ver.KillablePs)
    }
    foreach ($c in $sus.Suspects) {
        if ([int]$c.Pid -eq [int]$State['server_pid'] -or [int]$c.Pid -eq [int]$State['serve_pid']) { continue }
        if ($killable -contains [int]$c.Pid) { continue }
        $res.Reasons += ("unrecorded suspect process pid {0} [{1}] {2} - refusing; resolve by hand" -f `
            $c.Pid, $(if ($c.Name) { $c.Name } else { 'UNREADABLE-NAME' }), $(if ($c.ExePath) { $c.ExePath } else { '<unreadable path>' }))
    }
    if ($res.Reasons.Count) { if ($w.Proc) { $w.Proc.Dispose() }; if ($s.Proc) { $s.Proc.Dispose() }; return $res }

    # ---- kill pass: server first, then own descendants, wrapper last ------------
    function Kill-Confirmed($o, [int]$waitMs) {
        # $o = Open-Q4Process result with State ok; handle is the identity anchor.
        # A kill can race a NATURAL exit (e.g. the wrapper exits because its server
        # died): a provably exited process IS confirmed gone, not a failure.
        try {
            if ($o.Proc.HasExited) { return $true }
            $o.Proc.Kill()
            return $o.Proc.WaitForExit($waitMs)
        } catch {
            try { return $o.Proc.HasExited } catch { return $false }
        }
    }
    if ($s.State -eq 'ok') {
        if (Kill-Confirmed $s 15000) { $res.Stopped += ("server pid {0}" -f $State['server_pid']) }
        else { $res.Result = 'blocked'; $res.Reasons += ("server pid {0} kill NOT confirmed - state preserved" -f $State['server_pid']) }
    }
    if ($s.Proc) { $s.Proc.Dispose() }
    if ($res.Result -eq 'blocked') { if ($w.Proc) { $w.Proc.Dispose() }; return $res }
    foreach ($kp in $killable) {
        $entry = @($inv.Procs | Where-Object { $_.Pid -eq [int]$kp })[0]
        # Identity at kill time: open a handle, read ITS creation time, and compare with
        # the CIM row's creation time at MICROSECOND precision - Win32_Process.CreationDate
        # is DMTF (microseconds), .NET ticks are 100ns, so exact equality would flag every
        # legitimate child as 'reused' (measured: 1-tick truncation). A PID reused between
        # scan and kill has a different creation time; the kill itself goes through the
        # held handle, which can never retarget to a different process.
        $kpProc = $null
        try { $kpProc = [System.Diagnostics.Process]::GetProcessById([int]$kp) } catch { }
        if ($kpProc) {
            $ht = $null
            try { $ht = $kpProc.StartTime.ToUniversalTime().Ticks } catch { }
            $sameInstance = ($null -ne $ht -and [math]::Floor($ht / 10) -eq [math]::Floor([long]$entry.CreatedTicks / 10))
            if ($sameInstance) {
                try {
                    if (-not $kpProc.HasExited) { $kpProc.Kill() }
                    if ($kpProc.WaitForExit(5000)) { $res.Stopped += ("own child pid {0}" -f $kp) }
                    else { $res.Result = 'blocked'; $res.Reasons += ("own child pid {0} kill NOT confirmed" -f $kp) }
                } catch {
                    # a kill racing a natural exit is still a confirmed exit
                    $ex = $false; try { $ex = $kpProc.HasExited } catch { }
                    if ($ex) { $res.Stopped += ("own child pid {0} (exited)" -f $kp) }
                    else { $res.Result = 'blocked'; $res.Reasons += ("own child pid {0} kill failed: {1}" -f $kp, $_.Exception.Message) }
                }
            } else {
                $res.Result = 'blocked'
                $res.Reasons += ("own child pid {0} creation time drifted between scan and kill - ambiguous, not signalled" -f $kp)
            }
            $kpProc.Dispose()
        }
        # absent at kill time => already gone, nothing to do
    }
    if ($res.Result -eq 'blocked') { if ($w.Proc) { $w.Proc.Dispose() }; return $res }
    if ($w.State -eq 'ok') {
        if (Kill-Confirmed $w 5000) { $res.Stopped += ("wrapper pid {0}" -f $State['serve_pid']) }
        else { $res.Result = 'blocked'; $res.Reasons += ("wrapper pid {0} kill NOT confirmed - state preserved" -f $State['serve_pid']) }
    }
    if ($w.Proc) { $w.Proc.Dispose() }
    if ($res.Result -eq 'blocked') { return $res }

    # ---- final truth: strict scan, nothing of ours may remain --------------------
    $inv2 = Get-Q4ProcessInventory
    if (-not $inv2.Ok) { $res.Result = 'blocked'; $res.Reasons += ('final inventory unreadable: ' + $inv2.Reason); return $res }
    $sus2 = Get-Q4SuspectOwn -Inventory $inv2
    if ($sus2.Reason) { $res.Result = 'blocked'; $res.Reasons += $sus2.Reason; return $res }
    if ($sus2.Suspects.Count) {
        $res.Result = 'blocked'
        foreach ($c in $sus2.Suspects) { $res.Reasons += ("survivor pid {0} [{1}] after teardown - state preserved" -f $c.Pid, $c.Name) }
        return $res
    }
    $res.Result = 'clean'
    return $res
}