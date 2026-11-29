<#
  start.ps1  -  start llama-server detached, then wait for the model to ACTUALLY load.

  Same reason start.sh exists: a fixed sleep lies to you. A 196K-context boot takes tens of
  seconds on NTFS and minutes if the model is still being read across the WSL bridge, so this
  polls /health and only then reports ready (or breaks early if the log shows an allocation
  failure, which is how a too-big CTX announces itself).

  Usage (start.cmd is the policy-proof wrapper - this box is AllSigned at LocalMachine scope, so
  a bare ".\start.ps1" is refused; see start.cmd for the reasoning):
      .\..\start.cmd                                  # q5 at 262,144 ctx, bound to all (LAN + WSL)
      start.cmd q4                                    # the q4 profile (same as -P q4)
      start.cmd -Tier large                           # 163,840 ctx: most VRAM headroom
      start.cmd -Bind loopback                        # Windows-local only; no API key required
      start.cmd -Bind wsl                             # the WSL adapter's IP only
      start.cmd -WhatIf                               # show the resolved command, launch nothing
      start.cmd -TimeoutSec 1200                      # longer wait, e.g. a cold file cache (default 900)

  Any knob you pass is forwarded to serve.ps1; anything you omit keeps serve.ps1's default.
  Port: -Port, else env PORT, else 8000. The resolved port is forwarded, so both scripts agree.
  Ready means: the listener on the port is the server this script started (a descendant of its
  serve.ps1, running the same binary). Anything else on the port is refused, never reported ready.
  Logs: C:\ModelServe\logs\server.out.log + server.err.log, PID in C:\ModelServe\server.pid.
  Track 32303 (default) runs the server in its own console: its output is the per-boot
  logs\server32303-<stamp>.log, which this script watches.
  Identity of what was started (creation times) goes to C:\ModelServe\server.state, for stop.ps1.
#>
[CmdletBinding()]
param(
    [string]$Q, [string]$P, [string]$Tier, [string]$Model, [string]$ModelDir,
    [int]$Ctx, [int]$Npred, [string]$Split, [string]$Ngl, [string]$Kv, [string]$Mm,
    [string]$KvDraft, [string]$OvTensor,
    [int]$Batch, [int]$Ubatch, [string]$MinP, [int]$Port, [string]$Bind, [string]$Alias,
    [string]$Spec, [int]$SpecMax, [int]$Ceil,
    [string]$Bin, [string]$CacheDir, [int]$CacheMax, [int]$Ctxcp, [int]$Cms, [int]$CacheRam,
    [string]$KvV, [int]$ImageMinTokens, [int]$ImageMaxTokens, [int]$MtmdBatchMaxTokens,
    [ValidateSet('prebuilt','28092','32303')][string]$Track,
    [switch]$NoVerify, [switch]$NoCacheDir,
    [int]$TimeoutSec = 900,
    # Anything that is not a start.ps1 parameter is forwarded to serve.ps1 verbatim, which already
    # appends its own tail to the llama-server argv. Without this, `start.cmd ... -lv 4` dies with
    # "A parameter cannot be found that matches parameter name 'lv'" even though serve.cmd accepts
    # it - the passthrough existed on one side of the pair only.
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$ExtraArgs,
    [switch]$WhatIf
)

. (Join-Path $PSScriptRoot 'config.ps1')

$servePs1 = Join-Path $PSScriptRoot 'serve.ps1'
$LogDir = $script:MSLogs
$outLog = Join-Path $LogDir 'server.out.log'
$errLog = Join-Path $LogDir 'server.err.log'

# ---- resolve once, before anything is written --------------------------------------------
# -WhatIf is documented as "show the resolved command, launch nothing": nothing below this line
# until the WhatIf branch may create, rename or write a file.
$Port    = if ($Port) { $Port } elseif ($env:PORT) { [int]$env:PORT } else { 8000 }
$trackEff = if ($PSBoundParameters.ContainsKey('Track')) { $Track } elseif ($env:TRACK) { $env:TRACK } else { '32303' }
$binEff   = if ($Bin) { $Bin } elseif ($env:BIN) { $env:BIN } else { '' }
$Exe      = Resolve-MSExe -Bin $binEff -Track $trackEff
# Bind keyword resolved ONCE, through the shared resolver (config.ps1), into a LITERAL address that is
# handed to serve.ps1. The child then cannot pick a different adapter than the one we poll and advertise.
$bindIn  = if ($Bind) { $Bind } elseif ($env:BIND) { $env:BIND } else { 'all' }
$bindRes = Resolve-MSBind -Bind $bindIn -Port $Port
if (-not $bindRes -or -not $bindRes.BindHost) { Write-Host 'bind resolution returned no address - see lines above' -ForegroundColor Red; exit 1 }
$BindHost = $bindRes.BindHost
$PollHost = $bindRes.PollHost

if (-not $WhatIf -and -not (Test-Path $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }

# Refuse to stack a second server on top of a live one: two processes fighting over the same
# VRAM is the fastest route to the driver reset this box is already prone to.
if (-not $WhatIf) {
    $live = @(Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction SilentlyContinue)
    if ($live.Count) {
        Write-Host ("refusing: {0} llama-server process(es) already running" -f $live.Count) -ForegroundColor Red
        $live | ForEach-Object {
            $c = ("" + $_.CommandLine) -replace '\s+', ' '
            if ($c.Length -gt 110) { $c = $c.Substring(0, 110) + '...' }
            Write-Host ('  pid ' + $_.ProcessId + '  ' + $c)
        }
        Write-Host '  use stop.cmd first (or check.cmd)' -ForegroundColor Red
        exit 1
    }
    # A recorded boot counts as running only if its PID still has the recorded creation time.
    $old = Read-MSState
    if ($old -and $old['serve_pid']) {
        $o = Open-MSProcess ([int]$old['serve_pid']) ([long]$old['serve_ticks'])
        if ($o.Proc) { $o.Proc.Dispose() }
        if ($o.State -eq 'ok') {
            Write-Host ("already running as PID {0} (server.state) - use stop.cmd first (or check.cmd)" -f $old['serve_pid']) -ForegroundColor Red
            exit 1
        }
    }
    # Something already listening on the port: refuse before launching, never after.
    $owners = Get-MSPortOwners -Port $Port
    if ($owners.Count) {
        Write-Host ("refusing: port {0} is already listening" -f $Port) -ForegroundColor Red
        foreach ($o in $owners) {
            $path = (Get-CimInstance Win32_Process -Filter "ProcessId=$o" -ErrorAction SilentlyContinue).ExecutablePath
            Write-Host ("  pid {0}  {1}" -f $o, $path) -ForegroundColor Red
        }
        Write-Host '  not ours (or not stopped); nothing was launched or changed.' -ForegroundColor Red
        exit 1
    }
}

# One fresh pair of logs per boot, previous boots kept (max 10, MS_LOG_KEEP to change).
# After the "refuse to stack" gate, so a rejected boot never archives the logs of the server that
# is still running. Failure to rename is a warning, never a reason to skip the launch.
if (-not $WhatIf) {
    foreach ($lg in @($outLog, $errLog)) {
        $rot = Invoke-MSLogRotate -Path $lg
        if ($rot -like 'FAILED*') {
            Write-Host ("  log rotate {0} (previous instance still holds it) - this boot overwrites {1}" -f $rot, $lg) -ForegroundColor Yellow
        }
    }
}

# Forward ONLY what the caller actually set. Re-defaulting here would silently override
# serve.ps1's own defaults and the two files would drift apart. Port is the exception: it is
# always forwarded, already resolved above.
$forward = @()
foreach ($name in @('Q','P','Tier','Model','ModelDir','Ctx','Npred','Split','Ngl','Kv','KvV','Mm',
                    'KvDraft','OvTensor','Batch','Ubatch','MinP','Alias','Spec','SpecMax','Ceil',
                    'Bin','CacheDir','CacheMax','Ctxcp','Cms','CacheRam','ImageMinTokens','ImageMaxTokens',
                    'MtmdBatchMaxTokens','Track')) {
    if ($PSBoundParameters.ContainsKey($name)) { $forward += ('-{0}' -f $name); $forward += ("" + $PSBoundParameters[$name]) }
}
$forward += '-Port', "$Port"
$forward += '-Bind', $BindHost
if ($NoVerify)   { $forward += '-NoVerify' }
if ($NoCacheDir) { $forward += '-NoCacheDir' }

# 32303 runs in its own console, so its output lands in --log-file, not in server.out/err.log. Name
# that file here, so this script can watch it. Other tracks keep their output in the two logs above.
$srvLog = ''
if ($trackEff -eq '32303') {
    $srvLog = Join-Path $LogDir ("server32303-{0}.log" -f (Get-Date -Format yyyyMMdd-HHmmss))
    $forward += '-ServerLog', $srvLog
}
# Forwarded last so a passthrough can never be mistaken for one of our own switches.
if ($ExtraArgs) { $forward += $ExtraArgs }
$tailLogs = @($outLog, $errLog) + @($srvLog | Where-Object { $_ })
$progLog  = if ($srvLog) { $srvLog } else { $errLog }
$showLog  = if ($srvLog) { $srvLog } else { $outLog }

# -WhatIf: reuse serve.ps1's own -DryRun so there is exactly ONE place that knows how the
# command line is assembled. Reimplementing it here would let the two disagree.
if ($WhatIf) {
    $dry = @($forward) + @('-DryRun')
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $servePs1 @dry
    Write-Host ("(would poll http://{0}:{1}/health, log {2})" -f $PollHost, $Port, $showLog)
    exit $LASTEXITCODE
}

$childArgs = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $servePs1) + $forward
function Trunc($s, $n) { if (-not $s) { return '' }; $s = ($s | Out-String) -replace "\r?\n", ' '; if ($s.Length -le $n) { return $s } else { return $s.Substring(0, $n) + '...' } }

# Launch with a real console (not Hidden) so CTRL_BREAK can reach it.
# Use a minimal-height, off-screen window instead of Hidden.
$p = Start-Process -FilePath 'powershell.exe' -ArgumentList $childArgs `
        -WorkingDirectory $script:MSBin `
        -WindowStyle Minimized -PassThru `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog

# A PID we can poll, and never continue without one. -PassThru can return an object whose .Id is
# EMPTY when the child has already exited. Ask the OS instead of trusting the object.
$childId = $null
if ($p) { $childId = $p.Id }
if (-not $childId) {
    $kid = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId={0}" -f $PID) -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -eq 'powershell.exe' -and ("" + $_.CommandLine) -match 'serve\.ps1' })[0]
    if ($kid) { $childId = [int]$kid.ProcessId
        Write-Host ("  (Start-Process gave no usable PID; tracking child {0})" -f $childId) -ForegroundColor DarkGray }
}
$serveTicks = 0
if ($childId) { try { $serveTicks = Get-MSTicks ([int]$childId) } catch { $serveTicks = 0 } }
if (-not $serveTicks) {
    Write-Host 'child exited immediately and left no identity to track - last log lines:' -ForegroundColor Red
    Get-Content $tailLogs -Tail 10 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ('  ' + (Trunc $_ 170)) }
    Remove-Item $script:MSPidFile, $script:MSState -ErrorAction SilentlyContinue
    exit 1
}
# server.pid stays a plain PID (old tools read it); server.state carries the identities.
Set-Content -Path $script:MSPidFile -Value $childId
$state = @{ serve_pid = $childId; serve_ticks = $serveTicks; exe = $Exe; port = $Port; bind = $BindHost }
Write-MSState $state
Write-Host ("launched PID {0}  log {1}" -f $childId, $showLog)

$deadline = (Get-Date).AddSeconds($TimeoutSec)
$startAt = Get-Date
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 3
    $elapsed = [int]((Get-Date) - $startAt).TotalSeconds
    $o = Open-MSProcess ([int]$childId) ([long]$serveTicks)
    if ($o.Proc) { $o.Proc.Dispose() }
    if ($o.State -ne 'ok') {
        Write-Host "process exited early - last log lines:" -ForegroundColor Red
        Get-Content $tailLogs -Tail 8 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ('  ' + (Trunc $_ 170)) }
        Remove-Item $script:MSPidFile, $script:MSState -ErrorAction SilentlyContinue
        exit 1
    }
    # Record the Launcher as soon as it exists. Record a server CANDIDATE only when its argv proves it
    # serves; probes (--help, --list-devices) never qualify. The readiness check overwrites it.
    $dirty = $false
    $lnc = @(Get-MSDescendants -Roots @([int]$childId) -MaxDepth 1 | Where-Object { $_.Name -eq 'Launcher.exe' })
    if ($lnc.Count -and -not $state.ContainsKey('launcher_pid')) {
        try { $state['launcher_pid'] = [int]$lnc[0].ProcessId; $state['launcher_ticks'] = Get-MSTicks ([int]$lnc[0].ProcessId); $dirty = $true } catch { $state.Remove('launcher_pid') }
    }
    $cand = @(Get-MSServingUnder -Roots @([int]$childId) -Exe $Exe)
    if ($cand.Count -eq 1 -and [int]$cand[0].ProcessId -ne [int]$state['server_pid']) {
        try { $state['server_pid'] = [int]$cand[0].ProcessId; $state['server_ticks'] = Get-MSTicks ([int]$cand[0].ProcessId); $dirty = $true } catch { }
    }
    if ($dirty) { Write-MSState $state }
    # A too-large context fails as an allocation abort, not as a slow load. Break on it
    # instead of waiting out the whole timeout.
    if ((Get-Content $tailLogs -Tail 30 -ErrorAction SilentlyContinue) -join ' ' -match
        'out of memory|failed to allocate|SIGABRT|Segmentation|std::bad_alloc') {
        Write-Host "allocation failure in the log - last lines:" -ForegroundColor Red
        Get-Content $tailLogs -Tail 10 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ('  ' + (Trunc $_ 170)) }
        exit 1
    }
    $h = Get-MSHealth -Host_ $PollHost -Port $Port
    # Print where it actually is, every poll, with REAL elapsed seconds.
    Write-Host ('  [{0,4} s / {1} s] health={2}  log: {3}' -f $elapsed, $TimeoutSec, $(if ($h) { Trunc $h 60 } else { 'no-answer' }), (Trunc (Get-Content $progLog -Tail 1 -ErrorAction SilentlyContinue) 110))
    if ($h -and ($h -like '*"ok"*' -or $h -like '*health_not_supported*')) {
        # Health alone proves nothing: any process can answer on a port. The listener must be our
        # server. Retry the owner query briefly, since a slow query can come back empty.
        $owners = Get-MSPortOwners -Port $Port -Tries 5
        $foreign = @($owners | Where-Object { -not (Test-MSDescendant -ProcId $_ -AncestorPid ([int]$childId) -Exe $Exe) })
        if ($owners.Count -eq 0 -or $foreign.Count -gt 0) {
            Write-Host ("NOT READY: port {0} answers, but its listener is not the server this script started." -f $Port) -ForegroundColor Red
            foreach ($o in $(if ($owners.Count) { $owners } else { @() })) {
                $path = (Get-CimInstance Win32_Process -Filter "ProcessId=$o" -ErrorAction SilentlyContinue).ExecutablePath
                Write-Host ("  listener pid {0}  {1}" -f $o, $path) -ForegroundColor Red
            }
            Write-Host '  nothing was stopped. stop.cmd stops only what server.state records.' -ForegroundColor Red
            exit 1
        }
        # The verified listener IS the server: record it (replacing any candidate) BEFORE reporting ready.
        $srvPid = [int]$owners[0]
        try { $state['server_pid'] = $srvPid; $state['server_ticks'] = Get-MSTicks $srvPid }
        catch { Write-Host 'NOT READY: the listener exited before it could be recorded.' -ForegroundColor Red; exit 1 }
        Write-MSState $state
        if ($h -like '*health_not_supported*') { Write-Host "ready (health_not_supported): $h"; exit 0 }
        $key = Resolve-MSApiKey
        $hdr = @{}
        if ($key) { $hdr['Authorization'] = 'Bearer ' + $key.Value }
        $served = ''
        try {
            $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 10 -Headers $hdr -Uri ('http://{0}:{1}/v1/models' -f $PollHost, $Port)
            $served = ((ConvertFrom-Json $r.Content).data | ForEach-Object { $_.id }) -join ', '
        } catch { $served = '<unreadable>' }
        Write-Host ("ready: {0}" -f $h)
        Write-Host ("  served as : {0}" -f $served)
        foreach ($f in $bindRes.Faces) { Write-Host ("  " + $f) }
        if ($bindRes.Hint) {
            Write-Host '  firewall : LAN clients still need the inbound rule (elevated, once):' -ForegroundColor DarkGray
            Write-Host ("             " + $bindRes.Hint) -ForegroundColor DarkGray
        }
        Write-Host '  in pi      : the model entry id must match the booted profile -' -ForegroundColor DarkGray
        Write-Host '               llama.cpp IGNORES the incoming model name, so a mismatch' -ForegroundColor DarkGray
        Write-Host '               lets pi over-declare the context.' -ForegroundColor DarkGray
        if (-not $key) { Write-Host "  WARNING: no LLAMA_API_KEY found; clients will get 401." -ForegroundColor Yellow }
        exit 0
    }
}

Write-Host "NOT READY after ${TimeoutSec}s - last log lines:" -ForegroundColor Red
Get-Content $tailLogs -Tail 8 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ('  ' + (Trunc $_ 170)) }
exit 1
