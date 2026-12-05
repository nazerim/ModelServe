<#
  qwen4/win/stop.ps1  -  stop ONLY the qwen4 server this tree started. Identity-gated.

      stop.cmd                # stop the verified server, then its wrapper
                              # (qdc track: one bounded CTRL_BREAK flush first - README)
      stop.cmd -Immediate     # skip the flush window; also interrupts an in-flight
                              # graceful flush (its holder then kills under its own lock)
      stop.cmd -VerifyOnly    # report what is running, change nothing

  Review-enforced identity rules:
    * The shared start/stop mutex is taken FIRST (bounded wait, refusal on timeout), and
      server.state + the process inventories are (re)read AFTER the lock - decisions never
      act on a pre-lock snapshot a concurrent start may have invalidated. An ABANDONED
      mutex (previous holder died) is OWNED: conservative recovery, always released.
    * Invetories are STRICT: a failed CIM query is ambiguous and refuses - never "none".
    * server.state is REQUIRED to stop anything, and must parse against the v1 sentinel
      schema. Corrupt/legacy/unreadable state => REFUSE and PRESERVE the file; these
      scripts never overwrite or delete a state they cannot parse. No state + processes
      under our root (crash leftovers) OR llama-servers whose path/argv cannot be read
      (unattributable - could be this tree's) => report and refuse; only a READABLE path
      outside the root proves "not ours". Resolve deliberately by hand.
    * The teardown is Invoke-Q4VerifiedTeardown (lifecycle.ps1) - the SAME code start's
      failure cleanup uses. A kill needs ALL of: recorded PID, recorded creation time
      (still matching, handle-anchored), image under the canonical root, serving argv
      (recorded port + this model dir), and proven parentage to the recorded wrapper.
      Any ambiguity => refusal, wrapper NOT killed, no success claim, state stays.
    * Nothing outside the root is ever signalled; foreign processes are listed by
      pid + image path only (never their command lines).
    * The kill is the universal backstop. On the DEFAULT track (b12973) there is no
      disk cache, so nothing is flushed: verified hard-kill only, in-flight requests
      lost (README). On the qdc track a normal stop FIRST sends ONE CTRL_BREAK (the
      Q4Launch.exe stop verb - separate sender, dedicated hidden console, recipient
      scope proven by identity re-check on a held handle) and waits a bounded window
      on the verified handle for the disk-cache shutdown save, then the SAME verified
      kill pass runs (an exited server counts as stopped). The wait is interruptible:
      a run_token-scoped flush-abort event lets a concurrent stop -Immediate end the
      window and let THIS holder run the kill under its own lock (only the mutex
      holder ever signals, so a second CTRL_BREAK is impossible; the lock-free state
      read that names the event never decides what is touched). Reporting is
      observation-only: CONFIRMED needs self-exit PLUS a save line appended to the
      server log after the signal; a bare self-exit reports 'exited, save NOT
      VERIFIED'; aborted/timeout/no-send report that; completion is claimed only by
      the result line. -Immediate skips the flush for its own kill (start's failure
      cleanup and the ladder's abort/HALT paths must kill now). The native child
      additionally lives in a kill-on-close job held by Q4Launch.exe, so even a
      wrapper crash cannot orphan it.
#>
[CmdletBinding()]
param([switch]$VerifyOnly, [switch]$Immediate)

. (Join-Path $PSScriptRoot 'config.ps1')
Initialize-Q4Deployment
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
Assert-Q4TreeSafe                    # state/pid/stamp/shard FILES guarded against reparse too

function Show-Gpu {
    if ($env:OS -ne 'Windows_NT') { Write-Host '  (non-Windows: nvidia-smi skipped)'; return }
    $prev = $ErrorActionPreference; $script:ErrorActionPreference = 'Continue'
    try {
        $q = & nvidia-smi.exe --query-compute-apps=pid,process_name,used_memory --format=csv,noheader 2>$null
        if ($q) { $q | ForEach-Object { Write-Host ("  " + $_) } } else { Write-Host "  (no compute processes, or nvidia-smi silent)" }
    } catch { Write-Host '  (nvidia-smi unavailable)' } finally { $script:ErrorActionPreference = $prev }
}
function Show-StateLine($rd) {
    if ($rd.Status -eq 'ok') {
        Write-Host ("state: serve_pid={0} server_pid={1} port={2} run_token=yes (schema v1)" -f $rd.State['serve_pid'], $rd.State['server_pid'], $rd.State['port'])
    } elseif ($rd.Status -eq 'absent') { Write-Host 'state: none' }
    else { Write-Host ("state: {0} ({1}) - stop/start REFUSE until resolved by hand; the file is never overwritten" -f $rd.Status.ToUpper(), $rd.Reason) -ForegroundColor Red }
}

if ($VerifyOnly) {
    # read-only pass: current facts, no mutex needed (changes nothing either way)
    $rdv = Read-Q4State
    $invv = Get-Q4ProcessInventory
    $liveV = Get-Q4RunningLlamaServers -Inventory $invv
    Write-Host 'qwen4 llama-server processes:'
    if (-not $liveV.Ok) { Write-Host ("  UNREADABLE: {0} - cannot prove absence" -f $liveV.Reason) -ForegroundColor Red }
    else {
        # honest tri-state: unattributable is neither OURS nor provably foreign
        $attV = Get-Q4LlamaAttribution -Procs $liveV.Procs
        Write-Host 'under root (OURS - stop refuses on these without state):'
        $oursV = $attV.Ours
        if ($oursV.Count) { $oursV | ForEach-Object { Write-Host ("  pid {0}  {1}" -f $_.Pid, $_.ExePath) } } else { Write-Host '  none' }
        Write-Host 'unattributable llama-server processes (unreadable path/argv - stop REFUSES on these):'
        $unV = $attV.Unattributable
        if ($unV.Count) { $unV | ForEach-Object { Write-Host ("  pid {0}  path={1} argv={2}" -f $_.Pid, `
            $(if ("" + $_.ExePath) { $_.ExePath } else { 'UNREADABLE' }), $(if ("" + $_.CommandLine) { 'present' } else { 'UNREADABLE' })) -ForegroundColor Yellow } } else { Write-Host '  none' }
        Write-Host 'provably foreign llama-server processes (readable path outside the root; NEVER touched by this tree):'
        $forV = $attV.Foreign
        if ($forV.Count) { $forV | ForEach-Object { Write-Host ("  pid {0}  {1}" -f $_.Pid, $_.ExePath) -ForegroundColor Yellow } } else { Write-Host '  none' }
    }
    Show-StateLine $rdv
    Show-Gpu
    exit 0
}

# Shared with start.cmd: never interleave with a launch in progress. Taken BEFORE reading
# any state: every fact below is sampled UNDER the lock.
# A graceful stop can hold the lock for the whole flush window; an -Immediate stop (armed
# ladder monitor, deliberate instant kill) must still reach the server within seconds. It
# therefore retries the lock with bounded waits and, between retries, pokes the flush-abort
# event named from a lock-free schema-validated state read. That read is used ONLY to name
# the event - never to decide what is signalled or killed: the graceful holder wakes, runs
# the verified kill pass itself under its own held lock, and this caller then performs the
# ordinary verified teardown (server gone => clean confirmation). A second GRACEFUL stop
# never pokes: it simply refuses on the held lock, so only one CTRL_BREAK can ever be sent.
$lock = $null
if ($Immediate) {
    $tok0 = ''
    $rd0 = Read-Q4State
    if ($rd0.Status -eq 'ok') { $tok0 = "" + $rd0.State['run_token'] }
    $acqDeadline = (Get-Date).AddSeconds(45)
    while ($true) {
        $lock = Enter-Q4Mutex -TimeoutMs 1000
        if ($lock.Held) { break }
        if ($env:OS -eq 'Windows_NT' -and $tok0 -match '^[0-9a-f]{32}$') {
            try {
                $evA = [System.Threading.EventWaitHandle]::OpenExisting("Local\ModelServe-Qwen4-flush-abort-$tok0")
                [void]$evA.Set(); $evA.Dispose()
            } catch { }   # no event yet / already gone: keep retrying the lock
        }
        if ((Get-Date) -ge $acqDeadline) { break }
    }
} else {
    $lock = Enter-Q4Mutex -TimeoutMs 10000
}
if (-not $lock.Held) {
    Write-Host ("refusing: '{0}' is held (start/stop in progress) - nothing was read as final, nothing was signalled; retry." -f $script:Q4MutexName) -ForegroundColor Red
    exit 1
}
try {
    if ($lock.Abandoned) {
        Write-Host ("WARNING: '{0}' was ABANDONED (a previous holder died) - owned now; conservative verified recovery." -f $script:Q4MutexName) -ForegroundColor Yellow
    }
    $rd = Read-Q4State                                    # under the lock
    $inv = Get-Q4ProcessInventory                         # under the lock, STRICT
    $live = Get-Q4RunningLlamaServers -Inventory $inv

    if ($rd.Status -eq 'corrupt' -or $rd.Status -eq 'unreadable') {
        Write-Host ("refusing: server.state is {0} ({1})." -f $rd.Status, $rd.Reason) -ForegroundColor Red
        Write-Host '  corrupt/legacy state is PRESERVED, never overwritten or deleted by these scripts.' -ForegroundColor Red
        Write-Host '  resolve by hand: stop.cmd -VerifyOnly, confirm what runs, then remove/repair the file deliberately.' -ForegroundColor Red
        exit 1
    }

    if ($rd.Status -eq 'absent') {
        if (-not $live.Ok) {
            Write-Host ("refusing: process inventory unreadable ({0}) - cannot prove nothing of ours remains." -f $live.Reason) -ForegroundColor Red
            exit 1
        }
        # TRI-STATE attribution (review): Test-Q4PathUnderRoot is false for an UNREADABLE
        # path too, so the old under-root/else split filed a llama-server with unreadable
        # path/argv under "foreign" and claimed a successful stop next to a possible
        # server of this tree. Only a readable path OUTSIDE the root proves not-ours;
        # unattributable processes are ambiguous and refuse, same as the suspect scan.
        $att = Get-Q4LlamaAttribution -Procs $live.Procs
        $ours = $att.Ours
        $unattr = $att.Unattributable
        $foreign = $att.Foreign
        # helpers / serve wrappers under root are equally unadoptable without state
        $sus = Get-Q4SuspectOwn -Inventory $inv
        $extra = @($sus.Suspects | Where-Object { $_.Name -ine 'llama-server.exe' })
        if ($ours.Count -or $unattr.Count -or $extra.Count) {
            Write-Host ("refusing: no server.state, and the tree is not provably empty: {0} own process(es) under {1}, {2} unattributable llama-server process(es), {3} other own helper process(es)." -f `
                $ours.Count, $script:Q4Root, $unattr.Count, $extra.Count) -ForegroundColor Red
            Write-Host '  what cannot be attributed is NEVER filed as foreign: a possible server of this tree means the all-clear cannot be proven; these scripts never stop what they cannot match to a recorded boot.' -ForegroundColor Red
            $ours | ForEach-Object { Write-Host ("  pid {0}  {1}" -f $_.Pid, $_.ExePath) }
            $unattr | ForEach-Object { Write-Host ("  pid {0}  llama-server.exe path={1} argv={2}" -f $_.Pid, `
                $(if ("" + $_.ExePath) { $_.ExePath } else { 'UNREADABLE' }), $(if ("" + $_.CommandLine) { 'present' } else { 'UNREADABLE' })) }
            $extra | ForEach-Object { Write-Host ("  pid {0}  [{1}] {2}" -f $_.Pid, $_.Name, $_.ExePath) }
            Write-Host '  if this is yours from a crashed boot, stop it by hand after confirming its identity; production is never touched either way.' -ForegroundColor Red
            exit 1
        }
        Write-Host 'not running (no server.state, nothing of this tree provably present)'
        if ($foreign.Count) {
            Write-Host ("  {0} provably-foreign llama-server process(es) (readable path outside the root), left running:" -f $foreign.Count) -ForegroundColor Yellow
            $foreign | ForEach-Object { Write-Host ("    pid {0}  {1}" -f $_.Pid, $_.ExePath) }
        }
        Show-Gpu
        exit 0
    }

    # schema-valid state: the unified verified teardown (same code as start cleanup;
    # the graceful qdc flush runs ONLY here - an explicit stop - and never on -Immediate)
    $t = Invoke-Q4VerifiedTeardown -State $rd.State -Graceful:(-not $Immediate)
    # observation-only flush report; completion is claimed ONLY by the clean/blocked
    # result lines below, never by the flush line itself
    if ($t.Flush -eq 'confirmed') { Write-Host ("flush: CONFIRMED - " + $t.FlushDetail) -ForegroundColor Green }
    elseif ($t.Flush -eq 'exited') {
        Write-Host ("flush: " + $t.FlushDetail) -ForegroundColor Yellow
        Write-Host '       no disk-cache save line in the server log after the signal - save NOT VERIFIED' -ForegroundColor Yellow
    }
    elseif ($t.Flush -eq 'aborted') { Write-Host 'flush: ABORTED - an immediate-stop request ended the graceful window; no save claim' -ForegroundColor Yellow }
    elseif ($t.Flush -eq 'unconfirmed') { Write-Host 'flush: UNCONFIRMED - CTRL_BREAK not delivered or the window expired; no save claim' -ForegroundColor Yellow }
    foreach ($n in $t.Notes) { Write-Host ("  " + $n) -ForegroundColor DarkGray }
    if ($t.Stopped.Count) { Write-Host ("stopped: " + ($t.Stopped -join ', ')) }
    if ($t.Result -eq 'clean') {
        if (Remove-Q4StateFiles -RunToken $rd.State['run_token']) { Write-Host 'state removed (tree provably gone)' }
        else { Write-Host 'WARNING: teardown clean but state removal failed - resolve by hand' -ForegroundColor Yellow; exit 1 }
        $live2 = Get-Q4RunningLlamaServers
        if ($live2.Ok) {
            $att2 = Get-Q4LlamaAttribution -Procs $live2.Procs
            if ($att2.Foreign.Count) { Write-Host ("  note: {0} provably-foreign llama-server process(es) outside this root, untouched by design" -f $att2.Foreign.Count) -ForegroundColor DarkGray }
            if ($att2.Unattributable.Count) { Write-Host ("  WARNING: {0} unattributable llama-server process(es) (unreadable path/argv) appeared after the verified scan - this stop touched none of them, confirm by hand (stop.cmd -VerifyOnly)" -f $att2.Unattributable.Count) -ForegroundColor Yellow }
        }
        Write-Host 'GPU state after stop:'; Show-Gpu
        exit 0
    }
    foreach ($m in $t.Reasons) { Write-Host ("  " + $t.Result.ToUpper() + ": " + $m) -ForegroundColor Red }
    Write-Host ("kept {0} (stop incomplete - ambiguity is never a success)" -f $script:Q4State) -ForegroundColor DarkGray
    Write-Host 'GPU state after stop:'; Show-Gpu
    exit 1
} finally {
    Exit-Q4Mutex $lock
}