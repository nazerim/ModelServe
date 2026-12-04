<#
  qwen4/win/check.ps1  -  READ-ONLY preflight for the isolated Qwen4 deployment.
  Changes nothing (beyond creating the log dir if absent). Run after every reboot and
  before every probe day:

      check.cmd

  It answers, in order: is this tree isolated, are the pinned binaries in place and
  honest, are the shards verified, is the GPU headroom there, is the port free, what
  state does stop.cmd trust, and what must be true before start.cmd should succeed.
#>
[CmdletBinding()]
param([int]$Port = 0)

. (Join-Path $PSScriptRoot 'config.ps1')
Initialize-Q4Deployment
if (-not $Port) { $Port = $script:Q4Port }

function Line($k, $v, $warn) {
    $c = 'Gray'; if ($warn -eq 'ok') { $c = 'Green' } elseif ($warn) { $c = 'Yellow' }
    Write-Host ('  {0,-28}' -f $k) -NoNewline
    Write-Host $v -ForegroundColor $c
}
function Section($m) { Write-Host ("`n" + $m) -ForegroundColor Cyan }

Section 'QWEN4 ISOLATED DEPLOYMENT CHECK'
Line 'root' $script:Q4Root
$rp = @(Get-Q4ReparseOffenders -Paths (Get-Q4ManagedPaths -WithLogs))
if ($rp.Count) { Line 'reparse guard' ('OFFENDERS: ' + ($rp -join ', ') + ' - boots REFUSE until removed') 'warn' }
else { Line 'reparse guard' 'clean over root, children, and every managed file' 'ok' }
$prodHits = @($script:Q4Bin, $script:Q4Models, $script:Q4Logs, $script:Q4State, $script:Q4Verified |
    Where-Object { $_ -imatch 'C:\\ModelServe\\(win|models|logs|llama|cache)(\\|$)' })
if ($prodHits.Count) { Line 'isolation' ("BREACH: " + ($prodHits -join ', ')) 'warn' }
else { Line 'isolation' 'all paths under qwen4 root' 'ok' }
Line 'port' $Port
Line 'api key var' ($script:Q4ApiVar + ' (production LLAMA_API_KEY is never read)')
Line 'build pin' ($script:Q4Build + ' / CUDA ' + $script:Q4Cuda + ' (upstream PRERELEASE - README)')
Line 'bin (QWEN4_BIN)' ($script:Q4BinKind + ' -> ' + $script:Q4Exe) $(if ($script:Q4BinKind -eq 'qdc') { 'warn' } else { $null })
$cacheNote = 'unused (b12973 track sends no --cache-disk)'
if ($script:Q4BinKind -eq 'qdc') {
    if (Test-Path -LiteralPath $script:Q4Cache) {
        $cacheNote = ('qdc disk cache root, {0} config dir(s) (prompt text in clear)' -f @(Get-ChildItem -LiteralPath $script:Q4Cache -Directory -ErrorAction SilentlyContinue).Count)
    } else { $cacheNote = 'qdc track: dirs are created under it at first boot' }
}
Line 'cache root' $cacheNote
if ($script:Q4TestSeamsActive.Count) { Line 'test seams' ($script:Q4TestSeamsActive -join ', ') 'warn' }

Section 'binaries'
$verWant = $(if ($script:Q4BinKind -eq 'qdc') { $script:Q4QdcCommit } else { '12973' })
if (Test-Path -LiteralPath $script:Q4Exe) {
    $v = (Get-Q4Native -Exe $script:Q4Exe -Arguments @('--version')) -join "`n"
    $verLine = ($v | Select-String 'build|commit|version' | Select-Object -First 1)
    if ($verLine) { Line 'llama-server' ((("" + $verLine).Trim() + $(if ("" + $v -match $verWant) { '' } else { "  (NOT the pinned $verWant!)" }))) $(if ("" + $v -match $verWant) { 'ok' } else { 'warn' }) }
    else { Line 'llama-server' 'ran, but no version line matched' 'warn' }
    foreach ($d in @('ggml-cuda.dll', 'llama.dll', 'llama-common.dll', 'ggml.dll')) {
        $f = Join-Path $script:Q4ExeDir $d
        if (Test-Path -LiteralPath $f) { Line $d 'present' 'ok' } else { Line $d 'missing' 'warn' }
    }
    $cudart = @(Get-ChildItem -LiteralPath $script:Q4ExeDir -Filter 'cudart64*.dll' -ErrorAction SilentlyContinue)
    if ($cudart.Count) { Line 'cudart64*.dll' ($cudart[0].Name) 'ok' } else { Line 'cudart64*.dll' 'MISSING - cudart zip not extracted here' 'warn' }
    $chkFlags = @('--load-mode', '--spec-type', '--cache-ram', '--jinja', '--moe-cache-mib')
    if ($script:Q4BinKind -eq 'qdc') { $chkFlags += @('--cache-disk', '--cache-disk-max-size') }
    foreach ($f in $chkFlags) {
        Line ('flag ' + $f) (Test-Q4FlagSupport -Exe $script:Q4Exe -Flag $f) $(if ((Test-Q4FlagSupport -Exe $script:Q4Exe -Flag $f) -eq 'supported') { 'ok' } elseif ($f -eq '--moe-cache-mib') { $null } else { 'warn' })
    }
    $devs = ((Get-Q4Native -Exe $script:Q4Exe -Arguments @('--list-devices')) | Select-String 'CUDA\d') -join "`n"
    if ($devs -match "CUDA0:.*$([regex]::Escape($script:Q4Cuda0MustContain))") { Line 'CUDA0' ("contains '$($script:Q4Cuda0MustContain)', as assumed") 'ok' }
    elseif ($devs) { Line 'CUDA0' "NOT '$($script:Q4Cuda0MustContain)' - do not use positional splits until re-derived" 'warn' }
    else { Line 'devices' 'no CUDA enumeration from --list-devices' 'warn' }
} else { Line 'llama-server.exe' "missing - run install.cmd" 'warn' }

Section 'model shards (no blind promotion)'
$mv = Test-Q4ModelsVerified
$stamp = Get-Q4VerifiedStamp
foreach ($m in $script:Q4ModelFiles) {
    $p = Join-Path $script:Q4Models $m.File
    $st = $(if (Test-Path -LiteralPath $p) { (Get-Item -LiteralPath $p).Length } else { -1 })
    $tail = ''
    if ($stamp -and $stamp[$m.File] -and $stamp[$m.File]['sha256']) { $tail = '  stamp: ' + ("" + $stamp[$m.File]['sha256']).Substring(0, 12) + '...' }
    Line $m.File ('{0:N2} GiB{1}' -f ([Math]::Max($st, 0) / 1GB), $tail) $(if ($st -eq [long]$m.Size) { 'ok' } else { 'warn' })
}
Line 'verification' $mv $(if ($mv -eq 'ok') { 'ok' } else { 'warn' })
if ($mv -ne 'ok') { Line '' "fix: install.cmd -VerifyModels (full SHA-256 against the pinned manifest)" 'warn' }
$drv = $null
try { $drv = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($script:Q4Models)) } catch { }
if ($drv) { Line ('free on ' + $drv.Name) ('{0} GB' -f [math]::Round($drv.AvailableFreeSpace / 1GB, 1)) $(if ($drv.AvailableFreeSpace / 1GB -lt 55) { 'warn' } else { $null }) }

Section ("GPU headroom (fail closed below {0} MiB/GPU)" -f $script:Q4Defaults.GpuFloorMiB)
$gpu = Get-Q4GpuFreeMiB
if ($null -eq $gpu) { Line 'nvidia-smi' 'unavailable - start would refuse (or -SkipGpuCheck)' 'warn' }
else {
    for ($i = 0; $i -lt $gpu.Count; $i++) {
        Line ("GPU $i free") ('{0} MiB' -f $gpu[$i]) $(if ($gpu[$i] -ge [int]$script:Q4Defaults.GpuFloorMiB) { 'ok' } else { 'warn' })
    }
}

Section 'coexistence'
# Same shared lock as start/stop/install: state + process facts are sampled under it so
# a concurrent launch cannot invalidate them mid-read. Read-only: if the lock is held,
# these sections are reported UNVERIFIED rather than guessed.
$clk = Enter-Q4Mutex -TimeoutMs 3000
if (-not $clk.Held) {
    Line 'llama-server' 'UNVERIFIED: start/stop mutex held - inventory not sampled' 'warn'
    Line 'listener' 'UNVERIFIED: start/stop mutex held' 'warn'
    Line 'server.state' 'UNVERIFIED: start/stop mutex held' 'warn'
} else {
try {
$invC = Get-Q4ProcessInventory
$liveR = Get-Q4RunningLlamaServers -Inventory $invC
if (-not $liveR.Ok) { Line 'llama-server' ("UNREADABLE: {0} - start/stop would fail closed" -f $liveR.Reason) 'warn' }
elseif ($liveR.Procs.Count) {
    # tri-state (same rule as stop): unreadable path/argv is UNATTRIBUTABLE - a possible
    # server of this tree, never labeled foreign and never claimed "stop would never touch".
    $attC = Get-Q4LlamaAttribution -Procs @($liveR.Procs)
    foreach ($l in $attC.Ours) { Line ('llama-server pid ' + $l.Pid) ("{0}  [OURS]" -f $l.ExePath) 'warn' }
    foreach ($l in $attC.Unattributable) { Line ('llama-server pid ' + $l.Pid) ("{0}  [UNATTRIBUTABLE path/argv unreadable - start refuses; stop REFUSES too, never assumed foreign]" -f $(if ("" + $l.ExePath) { $l.ExePath } else { '<unreadable path>' })) 'warn' }
    foreach ($l in $attC.Foreign) { Line ('llama-server pid ' + $l.Pid) ("{0}  [foreign - start would refuse; stop would never touch it]" -f $l.ExePath) }
} else { Line 'llama-server' 'none running (strict inventory)' 'ok' }
$po = Get-Q4PortOwners -Port $Port
if (-not $po.Ok) { Line 'listener' ("UNREADABLE: {0} - start would fail closed" -f $po.Reason) 'warn' }
elseif ($po.Owners.Count) { Line 'listener' ("pid {0} on {1} - start would refuse" -f ($po.Owners -join ','), $Port) 'warn' }
else { Line 'listener' ("nothing on {0}" -f $Port) 'ok' }
$h = Get-Q4Health -Host_ '127.0.0.1' -Port $Port
if ($h) { Line 'health' $h 'ok' } else { Line 'health' 'no answer' }

Section 'auth / telemetry'
$key = Get-Q4ApiKey
if ($key) { Line $script:Q4ApiVar ('set ({0} scope, {1} chars)' -f $key.Scope, $key.Value.Length) 'ok' }
else { Line $script:Q4ApiVar 'not set (fine for loopback; required to bind anything else)' }
$prod = $null
foreach ($scope in @('Process', 'User', 'Machine')) { if ([Environment]::GetEnvironmentVariable('LLAMA_API_KEY', $scope)) { $prod = $scope; break } }
if ($prod) { Line 'LLAMA_API_KEY (production)' ("present ({0} scope) - qwen4 strips it from the child unless {1} supplies its own" -f $prod, $script:Q4ApiVar) }
else { Line 'LLAMA_API_KEY (production)' 'not visible' }
$tele = @(Get-Q4TelemetryOffenders)
if ($tele.Count) { Line 'telemetry token' ("FOUND: " + ($tele -join ', ') + ' - start would REFUSE') 'warn' }
else { Line 'telemetry' 'no opt-in token; child gets GGML_NO_TELEMETRY=1' 'ok' }

Section 'state'
$rd = Read-Q4State
if ($rd.Status -eq 'ok') {
    $st = $rd.State
    Line 'server.state' ('serve={0} server={1} port={2} (schema v1)' -f $st['serve_pid'], $st['server_pid'], $st['port'])
    $o = $null
    if ([int]$st['serve_pid'] -gt 0) { $o = Open-Q4Process ([int]$st['serve_pid']) ([long]$st['serve_ticks']); if ($o.Proc) { $o.Proc.Dispose() } }
    Line 'wrapper alive' $(if ($o -and $o.State -eq 'ok') { 'yes' } elseif ($o) { $o.State } else { 'no record' }) $(if ($o -and $o.State -eq 'ok') { 'ok' } else { 'warn' })
    if ([int]$st['server_pid'] -gt 0) {
        $os = Open-Q4Process ([int]$st['server_pid']) ([long]$st['server_ticks']); if ($os.Proc) { $os.Proc.Dispose() }
        Line 'native alive' $(if ($os.State -eq 'ok') { 'yes' } else { $os.State }) $(if ($os.State -eq 'ok') { 'ok' } else { 'warn' })
    } else { Line 'native alive' 'not published yet (boot in progress or died pre-launch)' }
} elseif ($rd.Status -eq 'absent') { Line 'server.state' 'none' }
else { Line 'server.state' ("{0}: {1} - start/stop REFUSE, file preserved" -f $rd.Status.ToUpper(), $rd.Reason) 'warn' }
} finally { Exit-Q4Mutex $clk }
}
if (Test-Path -LiteralPath $script:Q4Logs) { Line 'logs' $script:Q4Logs } else { Line 'logs' 'created on first start' }

Write-Host "`nreminder: every boot parameter here is INITIAL/UNVALIDATED - README.md lists what to measure first." -ForegroundColor DarkGray
