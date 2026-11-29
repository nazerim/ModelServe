<#
  check.ps1  -  read-only preflight for native-Windows serving.

  Nothing here changes state (except creating the log dir on first run). Run it before a
  benchmark day and after any reboot/driver update: several of these values are volatile or
  dynamic, and each one has already bitten this box once -
    * device order decides what --tensor-split means
    * the WSL adapter IP changes across boots
    * power limits reset to default when the driver loads
    * TDR resets the GPU if a submission blocks too long (WDDM only; WSL hides this)
    * a sleeping machine takes the server and both contexts with it

      check.cmd                # default port 8000
      check.cmd -Port 9000

  (check.cmd exists because LocalMachine execution policy on this box is AllSigned, which refuses
  a bare ".\check.ps1"; cmd.exe is not subject to ExecutionPolicy.)
#>
[CmdletBinding()]
param([int]$Port = 8000)

. (Join-Path $PSScriptRoot 'config.ps1')

function Line($k, $v, $warn) {
    $c = 'Gray'; if ($warn -eq 'ok') { $c = 'Green' } elseif ($warn) { $c = 'Yellow' }
    Write-Host ('  {0,-26}' -f $k) -NoNewline
    Write-Host $v -ForegroundColor $c
}
function Section($m) { Write-Host ("`n" + $m) -ForegroundColor Cyan }

Section 'MODEL-SERVE NATIVE CHECK'
Line 'root'      $script:MSRoot
Line 'build pin (prebuilt)' ($script:MSBuild + ' / CUDA ' + $script:MSCuda)

Section 'binaries'
if (Test-Path $script:MSExe) {
    # No Set-Location here: this script promises to change nothing, and a bare Set-Location
    # persists in the caller's session after it returns. The exe is called by absolute path, and
    # serve.ps1 has always done exactly that from C:\ - Windows resolves an app's own directory
    # for its DLLs regardless of cwd.
    $v = (Get-MSNative -Exe $script:MSExe -Arguments @('--version')) -join "`n"
    $verLine = ($v | Select-String 'build|commit|version' | Select-Object -First 1)
    # Guarded: ToString() on an empty Select-String result is a null-method call, and config.ps1
    # runs this whole file under ErrorActionPreference='Stop' - so a version string that changes
    # format would abort the preflight, on the one path where the preflight matters most.
    if ($verLine) { Line 'llama-server' "$verLine".Trim() } else { Line 'llama-server' 'ran, but no version line matched' 'warn' }
    foreach ($d in @('ggml-cuda.dll', 'cublasLt64_13.dll', 'cudart64_13.dll', 'llama-common.dll')) {
        $f = Join-Path $script:MSBin $d
        if (Test-Path $f) { Line $d 'present' 'ok' }
        else { Line $d 'MISSING - cudart zip not extracted into this folder' 'warn' }
    }
} else {
    Line 'llama-server.exe' "missing - run install-windows.cmd" 'warn'
}

Section 'devices (decides what --tensor-split means)'
if (Test-Path $script:MSExe) {
    $devs = ((Get-MSNative -Exe $script:MSExe -Arguments @('--list-devices')) | Select-String 'CUDA\d') -join "`n"
    if ($devs -match "CUDA0:.*$([regex]::Escape($script:MSCuda0MustContain))") {
        Line 'CUDA0' 'the 5070 Ti, as the splits assume' 'ok'
    } else {
        Line 'CUDA0' "NOT the $script:MSCuda0MustContain - re-derive every split before trusting one" 'warn'
    }
    ($devs -split "`n") | ForEach-Object { Line '' $_.ToString().Trim() }
} else { Line '' 'skipped (no binary)' 'warn' }

Section 'driver / power / TDR'
$smi = & nvidia-smi.exe --query-gpu=name,memory.total,memory.used,power.limit,power.max_limit --format=csv,noheader 2>$null
if ($smi) { $smi | ForEach-Object { Line '' $_ } }
$gd = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -ErrorAction SilentlyContinue
if ($gd) {
    Line 'TdrLevel'  $(if ($null -ne $gd.TdrLevel)  { $gd.TdrLevel }  else { 'default (3 = reset on timeout)' })
    Line 'TdrDelay'  $(if ($null -ne $gd.TdrDelay)  { "$($gd.TdrDelay) s" } else { 'default (2 s)' }) $(if ($null -eq $gd.TdrDelay -or $gd.TdrDelay -lt 8) { 'warn' } else { $null })
    if ($null -eq $gd.TdrDelay -or $gd.TdrDelay -lt 8) {
        Line '' 'long prefills on the display GPU can trip the watchdog; raise TdrDelay (needs a reboot)' 'warn'
    }
} else { Line 'GraphicsDrivers' 'unreadable' 'warn' }

Section 'sleep (a sleeping host kills the server mid-context)'
$scheme = (powercfg /getactivescheme) -join ''
Line 'scheme' ($scheme.Trim())
$s3 = ((powercfg /a) | Select-String 'Standby \(S3\)') -join ''
if ($S3) { Line 'S3 sleep' 'supported - verify the PC will not sleep while serving' 'warn' } else { Line 'S3 sleep' 'not offered on this config' 'ok' }

Section 'memory / disk'
$os = Get-CimInstance Win32_OperatingSystem
Line 'host RAM' ('{0} GB total, {1} GB free' -f [math]::Round($os.TotalVisibleMemorySize / 1MB, 1), [math]::Round($os.FreePhysicalMemory / 1MB, 1))
$pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue
if ($pf) {
    # Build the strings first: '-f' binds tighter than '-join', so inlining the join made the
    # format operator see one argument and throw.
    $pfName   = ($pf | ForEach-Object { $_.Name }) -join ', '
    $pfAllocGB = [math]::Round((($pf | Measure-Object -Property AllocatedBaseSize -Sum).Sum) / 1MB, 1)
    Line 'page file' ('{0} ({1} GB alloc)' -f $pfName, $pfAllocGB)
}
foreach ($d in @($script:MSRoot)) {
    $drive = ([System.IO.DriveInfo](($d -replace '\\.*', '\') + ':'))
    Line ('free on ' + $drive.Name) ('{0} GB' -f [math]::Round($drive.AvailableFreeSpace / 1GB, 1)) $(if ($drive.AvailableFreeSpace / 1GB -lt 50) { 'warn' } else { $null })
}

Section 'disk prompt cache'
# Report what serve.ps1 will actually be able to do, not what config asks for. The failure mode
# worth surfacing is a cache that silently never fills: an entry costs ~448 MiB + ~46 KiB per
# token, so a cap smaller than one entry means nothing is ever written (measured: "cache state:
# 0 prompts" with only a warning). --cache-dir also REPLACES --cache-ram; there is no tiering.
function CacheSupport($exe, $track) {
    $flag = if ($track -eq '32303') { '--cache-disk' } else { '--cache-dir' }
    return (Test-MSFlagSupport -Exe $exe -Flag $flag)
}
# Report BOTH binaries: which one supports the flag, and which one a plain start.cmd will use.
Line '--cache-dir/--cache-disk, prebuilt' (CacheSupport $script:MSExe 'prebuilt')
Line '--cache-dir, 28092'  (CacheSupport $script:MSExePatched '28092')
Line '--cache-disk, 32303' $(if (Test-Path $script:MSExe32303) { CacheSupport $script:MSExe32303 '32303' } else { 'absent' })
# Name the binary serve.ps1 will actually pick when the caller says nothing, and say what BUILD it
# is: the 'build pin' line above describes the prebuilt release track, which is no longer what a
# default boot runs, and a report that implies otherwise is the same class of lie as a PASS row for
# a context that never booted.
$defExe = $script:MSExe32303   # serve.ps1's default track
if (-not (Test-Path $defExe)) { $defExe = $script:MSExePatched }
$defParent = Split-Path -Parent $defExe
Line 'default binary' $(if ($defParent) { Split-Path -Leaf $defParent } else { 'cwd' })
Line 'default build'  (((Get-MSNative -Exe $defExe -Arguments @('--version')) | Select-Object -Last 1) -replace '^\s+', '')
if (Test-Path $script:MSExePatched) {
    Line 'patched build' $script:MSExePatched 'ok'
} else {
    Line 'patched build' ('absent ({0}) - the disk tier needs it' -f $script:MSExePatched)
}
Line 'cache dir' ($script:MSCacheDir + '\<identity>')
Line 'cache cap' ('{0} MiB ({1:N1} GiB) per identity dir' -f $script:MSCacheMaxMiB, ($script:MSCacheMaxMiB / 1024))
if (Test-Path $script:MSCacheDir) {
    # One subdirectory per identity. 28092 uses *.bin; 32303 uses *.cache. Check both.
    Get-ChildItem $script:MSCacheDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $bin28092 = @(Get-ChildItem $_.FullName -Filter '*.bin' -ErrorAction SilentlyContinue)
        $cache32303 = @(Get-ChildItem $_.FullName -Filter '*.cache' -ErrorAction SilentlyContinue)
        $total = $bin28092.Count + $cache32303.Count
        $g = [math]::Round(((($bin28092 | Measure-Object -Property Length -Sum).Sum + ($cache32303 | Measure-Object -Property Length -Sum).Sum) / 1GB), 2)
        Line ('  ' + $_.Name) ("{0} entries ({1} .bin + {2} .cache), {3} GiB" -f $total, $bin28092.Count, $cache32303.Count, $g)
    }
    $orphBin = @(Get-ChildItem $script:MSCacheDir -Filter '*.bin' -File -ErrorAction SilentlyContinue)
    $orphCache = @(Get-ChildItem $script:MSCacheDir -Filter '*.cache' -File -ErrorAction SilentlyContinue)
    if ($orphBin.Count -or $orphCache.Count) {
        $og = [math]::Round(((($orphBin | Measure-Object -Property Length -Sum).Sum + ($orphCache | Measure-Object -Property Length -Sum).Sum) / 1GB), 2)
        Line '  top-level orphans' ("{0} entries ({1} .bin + {2} .cache), {3} GiB - safe to delete" -f ($orphBin.Count + $orphCache.Count), $orphBin.Count, $orphCache.Count, $og) 'warn'
    }
} else {
    Line 'entries on disk' 'dir not created yet (first cache-enabled boot makes it)'
}

Section 'models on NTFS'
if (Test-Path $script:MSModels) {
    Get-ChildItem $script:MSModels -Filter '*.gguf' | Sort-Object Name | ForEach-Object {
        Line $_.Name ('{0:N2} GiB' -f ($_.Length / 1GB))
    }
    if (-not (Get-ChildItem $script:MSModels -Filter 'mmproj*' | Measure-Object).Count) {
        Line 'mmproj' 'MISSING - vision will not load' 'warn'
    }
} else { Line $script:MSModels 'no such directory - install-windows.cmd -Models ...' 'warn' }

Section 'network path (WSL -> Windows)'
$addr = Get-MSWslAddress
if ($addr) {
    Line 'wsl adapter' ('{0} = {1}/{2}' -f $addr.Alias, $addr.IP, $addr.Prefix) 'ok'
    Line 'wsl subnet'  $addr.Subnet
    $prof = Get-NetConnectionProfile -InterfaceAlias $addr.Alias -ErrorAction SilentlyContinue
    if ($prof) { Line 'firewall profile' $prof.NetworkCategory } else { Line 'firewall profile' 'unclassified (Public by default)' }
    # Measured on this box (2026-09-19): WSL -> host TCP reached the server with NO inbound rule
    # at all, because this adapter is the "vEthernet (WSL (Hyper-V firewall))" one and WSL-origin
    # traffic is not subject to the Defender firewall the way LAN traffic is. So a missing rule is
    # NOT proof of breakage - probe-from-wsl.sh is the authority, this is only inventory.
    $rule = $null
    try {
        # By display name (the exact string install-windows.ps1 creates) rather than enumerating
        # every TCP port filter in the firewall store and re-opening a rule per hit: this is a
        # after-every-reboot ritual, and the sweep was the slowest line in the file.
        $rule = Get-NetFirewallRule -DisplayName 'ModelServe llama-server (WSL only)' -ErrorAction SilentlyContinue
    } catch { Line 'firewall rules' 'cannot enumerate (run elevated to check)' 'warn' }
    if ($rule) { $rule | ForEach-Object { Line 'rule' ('{0} enabled={1} action={2}' -f $_.DisplayName, $_.Enabled, $_.Action) } }
    elseif ($null -eq $rule) { Line ('rule for TCP ' + $Port) 'none - fine if probe-from-wsl.sh says OPEN; add one only if it does not' }
} else { Line 'wsl adapter' 'not found - is WSL installed/running?' 'warn' }

Section 'auth'
$key = Resolve-MSApiKey
if ($key) { Line 'LLAMA_API_KEY' ('set ({0} scope, {1} chars)' -f $key.Scope, $key.Value.Length) 'ok' }
else { Line 'LLAMA_API_KEY' 'not set in Process/User/Machine -> non-loopback binds refused' 'warn' }

Section 'running now?'
if (Test-Path $script:MSPidFile) {
    $pid_ = (Get-Content $script:MSPidFile | Select-Object -First 1)
    if ($pid_ -and (Get-Process -Id $pid_ -ErrorAction SilentlyContinue)) { Line 'pid file' "$pid_ alive" 'ok' } else { Line 'pid file' "stale ($pid_)" 'warn' }
} else { Line 'pid file' 'none' }
$listening = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue
if ($listening) { $listening | ForEach-Object { Line 'listener' ('{0}:{1} pid {2}' -f $_.LocalAddress, $_.LocalPort, $_.OwningProcess) } }
else { Line 'listener' ("nothing on {0}" -f $Port) }
$h = Get-MSHealth -Host_ '127.0.0.1' -Port $Port
if (-not $h -and $addr) { $h = Get-MSHealth -Host_ $addr.IP -Port $Port }
if ($h) { Line 'health' $h 'ok' } else { Line 'health' 'no answer' }

Write-Host "`nlog dir: $script:MSLogs" -ForegroundColor DarkGray
