<#
  qwen4/win/install.ps1  -  provision the ISOLATED Qwen4 deployment under C:\ModelServe\qwen4.

      install.cmd                          # scripts + pinned binaries; models: instructions only
      install.cmd -Models shards           # ALSO download the 2 UD-Q6_K shards (~47.4 GiB)
      install.cmd -VerifyModels            # full SHA-256 pass over existing shards, write stamp
      install.cmd -DryRun                  # print every action, change nothing

  WHAT IT DOES
    1. creates the root layout (nothing outside it, ever)
    2. deploys these scripts to <root>\win (the running copy; repo stays the source)
    3. downloads the two PINNED b12973 win-cuda-13.5 assets into <root>\dl, verifies
       size AND SHA-256 against config.ps1 (values from the GitHub release API), extracts
       flat into <root>\llama and checks the critical DLLs
    4. models: default is DO NOTHING but print verified-manual-download commands;
       -Models shards downloads (resumable) and hash-checks; -VerifyModels re-hashes
       existing files and writes models.verified.txt, which serve/start require.

  WHAT IT DELIBERATELY DOES NOT DO (brief + isolation contract):
    - NO firewall rules, NO scheduled tasks, NO power settings, NO touching of
      C:\ModelServe\win | models | cache | llama | logs | server.pid | server.state.
    - No Q8_0 download by default (README lists it and the other future quants).
    - No model is trusted without a hash-verified stamp - an existing file of the right
      name and size is NOT enough for serving (no blind promotion).
#>
[CmdletBinding()]
param(
    [string]$Models = 'none',          # none | shards
    [switch]$VerifyModels,
    [switch]$Force,
    [switch]$DryRun
)

. (Join-Path $PSScriptRoot 'config.ps1')
Initialize-Q4Deployment
. (Join-Path $PSScriptRoot 'lifecycle.ps1')

function Step($n, $m) { Write-Host ("`n[{0}] {1}" -f $n, $m) -ForegroundColor Cyan }
function Info($m)     { Write-Host ("      " + $m) }
function Bad($m)      { Write-Host ("  !! " + $m) -ForegroundColor Red }

Step 0 'preflight'
if ($env:OS -ne 'Windows_NT' -and $env:QWEN4_TESTS_RUNNING -ne '1') {
    Bad 'this installer is for native Windows; run it from powershell.exe on the host'; exit 1
}
if ($env:OS -eq 'Windows_NT' -and -not [Environment]::Is64BitOperatingSystem) { Bad 'x64 required'; exit 1 }
Info "root        $script:Q4Root   (isolated; production paths are never referenced)"
Info "build pin   $script:Q4Build / CUDA $script:Q4Cuda (official prerelease - see README)"
if ($script:Q4TestSeamsActive.Count) {
    if ($env:QWEN4_TESTS_RUNNING -eq '1') { Info ("TEST SEAMS ACTIVE (refused outside tests): " + ($script:Q4TestSeamsActive -join ', ')) }
    else { Bad "test seams active outside tests: $($script:Q4TestSeamsActive -join ', ')"; exit 2 }
}
$szTotal = [long]0; foreach ($m in $script:Q4ModelFiles) { $szTotal += [long]$m.Size }
Info ("model manifest total: {0:N2} GiB ({1} files)" -f ($szTotal / 1GB), $script:Q4ModelFiles.Count)

# ---- same shared lock as start/stop: an install never interleaves with a boot ----
# Real runs hold the mutex for the WHOLE install (preflight before any transfer, then
# copies/downloads/extraction). A live or corrupt recorded deployment refuses the run.
# DryRun is read-only and needs no lock. Abandoned lock => conservative refusal.
$lock = $null
if (-not $DryRun) {
    $lock = Enter-Q4Mutex -TimeoutMs 10000
    if (-not $lock.Held) {
        Bad ("'{0}' is held (start/stop in progress) - refusing to race it; nothing changed." -f $script:Q4MutexName); exit 1
    }
    if ($lock.Abandoned) {
        Exit-Q4Mutex $lock
        Bad 'the start/stop mutex was ABANDONED (a previous holder died) - conservative recovery: run check.cmd / stop.cmd first, then re-run install.'; exit 1
    }
    $rdI = Read-Q4State
    if ($rdI.Status -eq 'corrupt' -or $rdI.Status -eq 'unreadable') {
        Bad ("server.state is {0} ({1}) - refusing to install over an unparseable state; resolve by hand (file preserved)." -f $rdI.Status, $rdI.Reason); exit 1
    }
    if ($rdI.Status -eq 'ok') {
        $liveBoot = $false
        foreach ($pair in @(@('serve_pid','serve_ticks'), @('server_pid','server_ticks'))) {
            if ([int]$rdI.State[$pair[0]] -gt 0) {
                $oI = Open-Q4Process ([int]$rdI.State[$pair[0]]) ([long]$rdI.State[$pair[1]])
                if ($oI.Proc) { $oI.Proc.Dispose() }
                if ($oI.State -eq 'ok' -or $oI.State -eq 'unreadable') { $liveBoot = $true }
            }
        }
        if ($liveBoot) { Bad 'a qwen4 boot is recorded running (or its identity is unreadable) - stop.cmd first; install refuses to overwrite a live deployment.'; exit 1 }
    }
}
try {

    Step 1 'root layout'
    foreach ($d in @($script:Q4Root, $script:Q4Bin, $script:Q4Models, $script:Q4Logs, $script:Q4Dl)) {
        if (-not (Test-Path -LiteralPath $d)) {
            if ($DryRun) { Info "(would create $d)" } else { New-Item -ItemType Directory -Force -Path $d | Out-Null; Info "created $d" }
        } else { Info "exists  $d" }
    }
    # Re-run the junction guard AFTER creation and before any write, over directories AND the
    # individual file paths this deployment will touch (shards, stamp, archives, exe).
    if (-not $DryRun) { Assert-Q4TreeSafe -WithLogs; Info "reparse guard: clean over root, children, and managed files" }

    # deploy the scripts out of the source tree (repo or \\wsl.localhost) onto NTFS
    $winLocal = Join-Path $script:Q4Root 'win'
    # Plain provider path: Resolve-Path's .Path provider-qualifies UNC sources, which would
    # then reach csc.exe literally (CS2001). $PSScriptRoot normalized stays a plain UNC/local path.
    $here = (Get-Q4PlainPath $PSScriptRoot).TrimEnd('\')
    if ($here -ine $winLocal) {
        # ONE explicit top-level file list drives both the guard and the copy (review: the old
        # copy was -Recurse while the guard walked one level). Subdirectories in tests\ are
        # reported and SKIPPED, never copied unguarded. Destinations checked: win\ and
        # win\tests\ dirs, every leaf file path, with full parent chains.
        $dstPaths = @($winLocal, (Join-Path $winLocal 'tests'))
        $copyPairs = @()
        foreach ($n in @('*.ps1', '*.cmd', '*.md', '*.cs')) {
            foreach ($f in @(Get-ChildItem -LiteralPath $here -Filter $n -File -ErrorAction SilentlyContinue)) {
                $d = Join-Path $winLocal $f.Name
                $copyPairs += @{ src = $f.FullName; dst = $d }
                $dstPaths += $d
            }
        }
        $srcTests = Join-Path $here 'tests'
        if (Test-Path -LiteralPath $srcTests) {
            $dstTests = Join-Path $winLocal 'tests'
            foreach ($f in @(Get-ChildItem -LiteralPath $srcTests -File -ErrorAction SilentlyContinue)) {
                $d = Join-Path $dstTests $f.Name
                $copyPairs += @{ src = $f.FullName; dst = $d }
                $dstPaths += $d
            }
            foreach ($di in @(Get-ChildItem -LiteralPath $srcTests -Directory -ErrorAction SilentlyContinue)) {
                Info ("skipping unguarded subdirectory in tests\: " + $di.Name + " (copy is file-only on purpose)")
            }
        }
        $rpb = @(Get-Q4ReparseOffenders -Paths $dstPaths)
        if ($rpb.Count) {
            Bad 'deploy destinations are compromised (reparse point or unreadable component) - NOTHING copied:'
            foreach ($b in $rpb) { Bad ("  " + $b) }
            Bad '  remove the reparse component (verify what it points at first) and re-run.'
            exit 2
        }
        Info ("deploy destination guard: clean over {0} target paths" -f $dstPaths.Count)
        if ($DryRun) { Info ("(would copy {0} guarded top-level files -> $winLocal, file-only)" -f $copyPairs.Count) }
        else {
            if (-not (Test-Path -LiteralPath $winLocal)) { New-Item -ItemType Directory -Force -Path $winLocal | Out-Null }
            if (-not (Test-Path -LiteralPath (Join-Path $winLocal 'tests'))) { New-Item -ItemType Directory -Force -Path (Join-Path $winLocal 'tests') | Out-Null }
            foreach ($cp in $copyPairs) { Copy-Item -LiteralPath $cp.src -Destination $cp.dst -Force }
            Info ("deployed {0} files -> $winLocal, file-by-file over the guarded set (repo stays the source)" -f $copyPairs.Count)
        }
    } else { Info "running from the deployed copy ($winLocal)" }

    # compile the native launch helper now so a boot never discovers a missing toolchain
    if (-not $DryRun) {
        $whyH = Install-Q4Helper -SourceDir $here
        if ($whyH) { Bad ("native launch helper unavailable: " + $whyH); exit 6 }
        Info 'Q4Launch.exe ready (compiled from Q4Launch.cs beside the scripts, hash-marked)'
    }

    # ---- binaries --------------------------------------------------------------
    Step 2 'pinned release assets (size + SHA-256 verified before extraction)'
    if ($env:QWEN4_TEST_SKIP_ASSETS -eq '1' -and $env:QWEN4_TESTS_RUNNING -eq '1') {
        Info 'SKIPPED via QWEN4_TEST_SKIP_ASSETS (test seam): no downloads, no extraction'
        $skipAssets = $true
    } else { $skipAssets = $false }
    if (-not $skipAssets) {
    foreach ($a in $script:Q4Assets) {
        $dest = Join-Path $script:Q4Dl $a.File
        $have = if (Test-Path -LiteralPath $dest) { (Get-Item -LiteralPath $dest).Length } else { -1 }
        $plan = Get-Q4TransferPlan -Have $have -Want ([long]$a.Size)
        if ($plan -eq 'complete' -and -not $Force) {
            $h = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
            if ($h -ieq $a.Sha256) { Info ("cached+hashed ok   {0}" -f $a.File); continue }
            Info ("cached size matches but SHA-256 FAILED the pin - deleting and re-downloading: {0}" -f $a.File)
            if (-not $DryRun) { Remove-Item -LiteralPath $dest -Force }
            $plan = 'absent'
        }
        if ($plan -eq 'oversize') {
            Info ("local file {0} ({1:N0} B) exceeds manifest size {2:N0} - cannot resume; replacing from zero" -f $a.File, $have, $a.Size)
            if (-not $DryRun) { Remove-Item -LiteralPath $dest -Force }
            $plan = 'absent'
        }
        if ($plan -eq 'resume') {
            Info ("partial download {0}: {1:N0} of {2:N0} bytes present - RESUMING remaining {3:N0} bytes (curl -C -)" -f $a.File, $have, $a.Size, ([long]$a.Size - $have))
        }
        if ($DryRun) { Info ("(would {0} {1})" -f $(if ($plan -eq 'resume') { 'resume' } else { 'download' }), $a.Url); continue }
        if ($plan -eq 'absent' -or $Force) { Info ("downloading {0}" -f $a.Url) }
        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
            & curl.exe -fL --retry 3 -C - -o $dest $a.Url
            if ($LASTEXITCODE -ne 0) { Bad "curl failed ($LASTEXITCODE) - retry, or fetch manually into $script:Q4Dl"; exit 1 }
        } else {
            $ProgressPreference = 'SilentlyContinue'
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -UseBasicParsing -Uri $a.Url -OutFile $dest -TimeoutSec 1800
        }
        $got = (Get-Item -LiteralPath $dest).Length
        if ($got -ne [long]$a.Size) { Bad ("size mismatch after transfer: got {0:N0} want {1:N0} - re-run to resume" -f $got, $a.Size); exit 1 }
        $h = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
        if ($h -ine $a.Sha256) { Bad ("SHA-256 mismatch: got {0} want {1} - NOT extracting, file kept for inspection" -f $h, $a.Sha256); exit 1 }
        Info ("verified       {0}  sha256 {1}" -f $a.File, $h)
    }
    }   # end if (-not $skipAssets) - Step 2

    Step 3 'extract (flat, beside the exes) - entries enumerated and guarded BEFORE extracting'
    if (-not $skipAssets) {
    # (b) review fix: enumerate EVERY entry of every staged zip; reject absolute / drive-
    #     letter / traversal (zip-slip) / NTFS-stream names, and reparse or unreadable
    #     components on EVERY destination (all DLL leaves included) - all before a single
    #     file is expanded. A compromised archive or a hijacked destination aborts the step.
    $hazard = @()
    foreach ($a in $script:Q4Assets) {
        $dest = Join-Path $script:Q4Dl $a.File
        if (-not (Test-Path -LiteralPath $dest)) { continue }
        $hz = @(Get-Q4ExtractHazards -Zip $dest -DestDir $script:Q4Bin)
        foreach ($h in $hz) { $hazard += ("{0}: {1}" -f $a.File, $h) }
    }
    if ($hazard.Count) {
        Bad 'archive entries or their extract targets are unsafe - NOTHING extracted:'
        foreach ($h in $hazard) { Bad ("  " + $h) }
        Bad '  re-verify the zip against the pinned SHA-256 (Step 2 re-downloads on mismatch)'
        Bad '  and inspect the destination directory for planted junctions. Refusing to expand.'
        exit 2
    }
    foreach ($a in $script:Q4Assets) {
        $dest = Join-Path $script:Q4Dl $a.File
        if (-not (Test-Path -LiteralPath $dest)) { continue }
        if ($DryRun) { Info "(would expand $($a.File) -> $script:Q4Bin)"; continue }
        Expand-Archive -Path $dest -DestinationPath $script:Q4Bin -Force
    }
    if (-not $DryRun) {
        # leaf verification over BOTH zips' expected outputs, not just the exe
        foreach ($need in @('llama-server.exe', 'ggml-cuda.dll')) {
            if (-not (Test-Path -LiteralPath (Join-Path $script:Q4Bin $need))) { Bad "missing $need after extraction"; exit 1 }
        }
        $dlls = @(Get-ChildItem -LiteralPath $script:Q4Bin -Filter '*.dll' -ErrorAction SilentlyContinue)
        Info ("{0} exes, {1} dlls in $script:Q4Bin" -f @(Get-ChildItem -LiteralPath $script:Q4Bin -Filter '*.exe').Count, $dlls.Count)
        if (-not ($dlls | Where-Object { $_.Name -like 'cudart64*' })) { Bad 'no cudart64*.dll found - the cudart zip did not extract'; exit 1 }
        # post-extract integrity: extracted leaves must still be plain files, not planted links
        $postBad = @(Get-Q4ReparseOffenders -Paths (@($script:Q4Exe) + @($dlls | ForEach-Object { $_.FullName })))
        if ($postBad.Count) {
            Bad 'reparse points appeared at extracted paths during expansion - NOT trusting the bin dir:'
            foreach ($b in $postBad) { Bad ("  " + $b) }
            exit 2
        }
        Info 'extract leaves verified (present, non-reparse)'
    }
    }   # end if (-not $skipAssets) - Step 3

    # ---- models ------------------------------------------------------------------
    Step 4 'model shards (pinned unsloth UD-Q6_K; no blind promotion)'
    $tokens = @($Models -split '[, ;]' | Where-Object { $_ } | ForEach-Object { $_.ToLower() })
    $badTok = @($tokens | Where-Object { $_ -notin @('none', 'shards', 'all') })
    if ($badTok.Count) { Bad ("unknown -Models value(s): " + ($badTok -join ', ') + "  (valid: none | shards)"); exit 2 }
    $wantShards = ($tokens -contains 'shards' -or $tokens -contains 'all')

    # Per-file transfer plan FIRST; free space is charged for the REMAINING bytes only
    # (review: a 75% shard costs 25%, a complete one costs nothing). Oversize entries are
    # refused outright - never resumed, never deleted, user data stays.
    $plans = @{}
    $needBytes = [long]0
    foreach ($m in $script:Q4ModelFiles) {
        $d0 = Join-Path $script:Q4Models $m.File
        $h0 = if (Test-Path -LiteralPath $d0) { (Get-Item -LiteralPath $d0).Length } else { -1 }
        $p0 = Get-Q4TransferPlan -Have $h0 -Want ([long]$m.Size)
        $plans[$m.File] = @{ plan = $p0; have = $h0 }
        if ($wantShards) {
            switch ($p0) {
                'complete' { }
                'resume'   { $needBytes += ([long]$m.Size - $h0) }
                'absent'   { $needBytes += [long]$m.Size }
                'oversize' { }   # never counted, never transferred
            }
        }
    }
    # Refuse on ANY oversize plan BEFORE the first byte of any shard is transferred (review:
    # the old in-loop refusal let an earlier absent shard download first). Files are listed,
    # never deleted or written.
    if ($wantShards) {
        $overs = @($script:Q4ModelFiles | Where-Object { $plans[$_.File].plan -eq 'oversize' })
        if ($overs.Count) {
            Bad ("oversized shard(s) detected - refusing BEFORE any transfer ({0} file(s)):" -f $overs.Count)
            foreach ($m in $overs) {
                Bad ("  {0}: local {1:N0} bytes EXCEEDS manifest {2:N0} - not resumable, not trustworthy" -f $m.File, $plans[$m.File].have, $m.Size)
            }
            Bad ('  These scripts do NOT delete files under models\ (an independent download may own them).')
            Bad ('  recovery: confirm what each file is; if corrupt or stale, remove or replace THOSE FILES BY HAND,')
            Bad ('  then re-run:  install.cmd -Models shards   (or -VerifyModels after a full manual download).')
            Bad ('  Nothing was transferred, deleted, or changed by this run.')
            exit 1
        }
    }
    if ($wantShards -and -not $DryRun) {
        $drv = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($script:Q4Models))
        $freeGB = [math]::Round($drv.AvailableFreeSpace / 1GB, 1)
        if ($needBytes -gt 0 -and $drv.AvailableFreeSpace -lt ($needBytes + 10GB)) {
            Bad ("refusing to download: {0} GB free on {1}, need {2:N2} GiB of REMAINING transfer + 10 GiB margin (per-file plans below)" -f $freeGB, $drv.Name, ($needBytes / 1GB))
            foreach ($m in $script:Q4ModelFiles) {
                $pi = $plans[$m.File]
                Bad ("  {0}: {1} (remaining {2:N0} of {3:N0} bytes)" -f $m.File, $pi.plan, ([long]$m.Size - [Math]::Max([long]$pi.have, 0)), $m.Size)
            }
            exit 1
        }
        Info ("{0} GB free on {1}; remaining transfer across plans: {2:N2} GiB" -f $freeGB, $drv.Name, ($needBytes / 1GB))
    }
    foreach ($m in $script:Q4ModelFiles) {
        $dst = Join-Path $script:Q4Models $m.File
        $have = $plans[$m.File].have
        $plan = $plans[$m.File].plan
        if ($plan -eq 'complete') { Info ("present (size)   {0} - hash NOT yet trusted; run -VerifyModels" -f $m.File); continue }
        if ($plan -eq 'oversize') { Bad ("internal error: oversize reached the transfer loop (precheck failed on {0})" -f $m.File); exit 3 }
        if (-not $wantShards) {
            if ($plan -eq 'resume') {
                Info ("partial          {0}: {1:N0} of {2:N0} bytes ({3}%) - the independent download continues; -Models shards could resume the rest" -f `
                    $m.File, $have, $m.Size, [math]::Round(100 * $have / [long]$m.Size))
            } elseif ($plan -eq 'absent') {
                Info ("absent           {0}  ({1:N2} GiB)" -f $m.File, ($m.Size / 1GB))
            }
            continue
        }
        if ($DryRun) {
            if ($plan -eq 'resume') { Info ("(would resume {0} remaining bytes of {1})" -f ([long]$m.Size - $have), $m.File) }
            else { Info ("(would download {0})" -f $m.Url) }
            continue
        }
        if ($plan -eq 'resume') {
            Info ("resuming         {0}: {1:N0} of {2:N0} bytes present, fetching the remaining {3:N0} (curl -C -)" -f $m.File, $have, $m.Size, ([long]$m.Size - $have))
        } else {
            Info ("downloading      {0}  (~{1:N1} GiB; resumable, re-run to continue)" -f $m.File, ($m.Size / 1GB))
        }
        if (-not $m.Url) { Bad "no download URL in the manifest for $m.File - refusing to guess"; exit 1 }
        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
            & curl.exe -fL --retry 3 -C - -o $dst $m.Url
            if ($LASTEXITCODE -ne 0) { Bad "curl failed ($LASTEXITCODE) - file left for resume"; exit 1 }
        } else { Bad 'curl.exe not found; use the manual commands in README.md'; exit 1 }
        $got = (Get-Item -LiteralPath $dst).Length
        if ($got -ne [long]$m.Size) { Bad ("size mismatch after download: {0} vs {1} - re-run to resume" -f $got, $m.Size); exit 1 }
        Info ("hashing          {0} (minutes for GiB-scale files)" -f $m.File)
        $h = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash
        if ($h -ine $m.Sha256) { Bad ("SHA-256 mismatch: got {0} want {1} - file kept as UNVERIFIED, not promoted" -f $h, $m.Sha256); exit 1 }
        Info ("verified         {0}" -f $m.File)
    }

    if ($VerifyModels) {
        $entries = @(); $miss = @()
        foreach ($m in $script:Q4ModelFiles) {
            $p = Join-Path $script:Q4Models $m.File
            if (-not (Test-Path -LiteralPath $p)) { $miss += $m.File; continue }
            $it = Get-Item -LiteralPath $p
            if ($it.Length -ne [long]$m.Size) { Bad ("{0}: size {1} != manifest {2} - remove or re-download" -f $m.File, $it.Length, $m.Size); exit 1 }
            if ($DryRun) { Info ("(would hash {0})" -f $m.File); continue }
            Info ("hashing {0}  ({1:N2} GiB - this takes minutes)" -f $m.File, ($it.Length / 1GB))
            $h = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash
            if ($h -ine $m.Sha256) { Bad ("{0}: SHA-256 {1} != pinned {2} - NOT promoted" -f $m.File, $h, $m.Sha256); exit 1 }
            $entries += @{ file = $m.File; size = $it.Length; mtime_ticks = $it.LastWriteTimeUtc.Ticks; sha256 = $h }
        }
        if ($miss.Count) { Bad ("missing shards: " + ($miss -join ', ')); Bad 'download them first (-Models shards, or README manual commands)'; exit 1 }
        if (-not $DryRun) { Write-Q4VerifiedStamp $entries; Info "stamp written: $script:Q4Verified (serve/start now trust these exact files)" }
    } else {
        Info 'not hashing (-VerifyModels not given) - serve/start will REFUSE until the stamp exists'
    }

    # ---- final report --------------------------------------------------------------
    Step 5 'verify + next steps'
    if (-not $DryRun -and (Test-Path -LiteralPath $script:Q4Exe)) {
        $v = (Get-Q4Native -Exe $script:Q4Exe -Arguments @('--version')) -join "`n"
        $vl = ($v | Select-String 'build|commit|version' | Select-Object -First 1)
        if ($vl) { Info ("binary: " + ("" + $vl).Trim()) } else { Info 'binary ran, but no version line matched' }
        $devs = ((Get-Q4Native -Exe $script:Q4Exe -Arguments @('--list-devices')) | Select-String 'CUDA\d') -join "`n"
        if ($devs) { ($devs -split "`n") | ForEach-Object { Info ("" + $_.Trim()) } }
        if ($devs -and $devs -notmatch "CUDA0:.*$([regex]::Escape($script:Q4Cuda0MustContain))") {
            Bad 'CUDA0 is not the expected card - positional --tensor-split values from any source are invalid here'
        }
    }
    Write-Host ""
    Write-Host "next steps:" -ForegroundColor Green
    Write-Host "  .\check.cmd                      # read-only preflight (port, GPU headroom, pins)"
    Write-Host "  .\start.cmd -DryRun              # all gates + resolved command, starts nothing"
    Write-Host "  .\start.cmd                      # real boot (needs shards + models.verified.txt)"
    Write-Host "  models: -Models shards, or the manual commands in README.md (hash-verified)"
    Write-Host "  this installer touched NO firewall rule, NO scheduled task, NO power setting,"
    Write-Host "  and NOTHING outside $script:Q4Root."
} finally {
    Exit-Q4Mutex $lock
}
