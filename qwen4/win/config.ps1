<#
  qwen4/win/config.ps1  -  shared defaults for the ISOLATED Qwen4 native-Windows server.

  Dot-sourced by serve.ps1, start.ps1, stop.ps1, check.ps1 and install.ps1 in this folder.
  EVERY caller must run `Initialize-Q4Deployment` immediately after dot-sourcing: on PS 5.1
  an `exit` at a dot-sourced file's top level only aborts the dot-source and lets the caller
  continue with half a config - so all fail-closed guards live inside Initialize (function
  scope), where `exit` terminates the calling script as intended.

  ROOT ISOLATION - the contract this file encodes:
    * Everything lives under C:\ModelServe\qwen4 (fixed, canonical). Nothing here reads,
      writes or imports from the production tree (C:\ModelServe\win|models|logs|llama*|
      cache|dl|spike, server.pid, server.state). QWEN4_ROOT exists ONLY for the test harness
      (QWEN4_TESTS_RUNNING=1); real boots cannot relocate or decorate the root, and a
      junction/symlink anywhere in the path chain is refused (Assert-Q4RootSafe).
    * Production settings are NOT inherited: own port (8001), own API-key variable
      (QWEN4_API_KEY, not LLAMA_API_KEY), own state/pid/log files, own start mutex.

  WHY THIS TREE EXISTS: first Windows boot of Qwen4-35B-A3B (MoE, 3B active) on llama.cpp
  b12973 official binaries. All runtime parameters below are INITIAL GUESSES sized to be
  safe on this box (47.4 GiB of weights vs 36 GiB of VRAM => lazy mmap, small ctx, 1 slot,
  MTP off, no disk cache). None of them is measured yet - see README.md.
  QWEN4_BIN selects the binary track: '' or 'b12973' (default, today's exact behaviour and
  argv) or 'qdc' (fork build b12988 + disk-cache-32303, commit df22210ee, under <root>\llama-qdc
  with the disk prompt cache ON) - any other value is refused. See README.md "Binary tracks".
#>

$ErrorActionPreference = 'Stop'

function Initialize-Q4Deployment {
    if ($script:Q4Inited) { return }

    # ---- root resolution and isolation guards -------------------------------
    $script:Q4RootDefault   = 'C:\ModelServe\qwen4'
    $raw = ''
    if ($env:QWEN4_ROOT) {
        if ($env:QWEN4_TESTS_RUNNING -ne '1') {
            Write-Host 'refusing: QWEN4_ROOT is honored only by the test harness (QWEN4_TESTS_RUNNING=1).' -ForegroundColor Red
            Write-Host "  a real deployment always uses $script:Q4RootDefault" -ForegroundColor Red
            exit 2
        }
        $raw = "" + $env:QWEN4_ROOT
    } else { $raw = $script:Q4RootDefault }
    # Canonicalize first: '..' , mixed separators and 8.3 names are resolved before ANY
    # textual comparison, so a decorated path cannot slip past the isolation guard.
    try { $canon = [System.IO.Path]::GetFullPath($raw) } catch { $canon = $null }
    if (-not $canon) {
        Write-Host "refusing: root '$raw' is not a canonicalizable path" -ForegroundColor Red
        exit 2
    }
    $canon = $canon.TrimEnd('\', '/')
    if ($canon -ilike 'C:\ModelServe') {
        Write-Host 'refusing: the deployment root IS the production root - nothing was created or written.' -ForegroundColor Red
        exit 2
    }
    if ($canon -imatch '^C:\\ModelServe\\([^\\]+)(\\|$)') {
        $first = $matches[1]
        # Test harness may ALSO use the dedicated Norton-exempt scratch namespace
        # C:\ModelServe\qwen4-test-scratch\<unique> (executable fixtures must not run
        # from TEMP: only C:\ModelServe is scan-exempt on this box). Real boots: qwen4 only.
        $allowed = @('qwen4')
        if ($env:QWEN4_TESTS_RUNNING -eq '1') { $allowed += 'qwen4-test-scratch' }
        if ($first -notin $allowed) {
            Write-Host ("refusing: root '{0}' sits inside production component '{1}' - not isolated; nothing was written." -f $canon, $first) -ForegroundColor Red
            exit 2
        }
    } elseif ($env:QWEN4_TESTS_RUNNING -ne '1') {
        Write-Host ("refusing: real deployments live at $script:Q4RootDefault; root '{0}' is neither that nor a test fixture." -f $canon) -ForegroundColor Red
        exit 2
    }
    $script:Q4Root     = $canon

    # ---- binary track (env QWEN4_BIN, exact allowlist: '' | 'b12973' | 'qdc') ----
    # qdc = llama.cpp b12988 + fork disk-cache-32303 (commit df22210ee with KV streaming stages A and M2 + compact indexer, source
    # C:\ModelServe\qwen4-build\src, staged by hand into <root>\llama-qdc alongside its
    # CUDA DLLs). It stays UNDER the deployment root so the reparse guards, managed-path
    # set and stop's under-root attribution work for it exactly as for b12973 - and stop
    # keeps working even when the stopping shell has no QWEN4_BIN set. Any other value is
    # refused (fail closed, nothing written). '' / 'b12973' keep today's behaviour byte-for-byte.
    $script:Q4QdcCommit = 'df22210ee'
    $binKind = if ($env:QWEN4_BIN) { ("" + $env:QWEN4_BIN).Trim().ToLowerInvariant() } else { '' }
    if ($binKind -eq '') { $binKind = 'b12973' }
    if ($binKind -ne 'b12973' -and $binKind -ne 'qdc') {
        Write-Host ("refusing: QWEN4_BIN='{0}' is not allowed (exact values: '' | 'b12973' | 'qdc')." -f `
            ((("" + $env:QWEN4_BIN)) -replace '[^A-Za-z0-9.,/=_*-]', '?')) -ForegroundColor Red
        Write-Host '  nothing was launched, read or written.' -ForegroundColor Red
        exit 2
    }
    $script:Q4BinKind  = $binKind
    $script:Q4Bin      = Join-Path $script:Q4Root 'llama'          # official b12973 (install.ps1 target, always)
    $script:Q4BinQdc   = Join-Path $script:Q4Root 'llama-qdc'      # qdc track (manual staging)
    $script:Q4Cache    = Join-Path $script:Q4Root 'cache'          # per-config disk prompt cache (qdc only)
    $script:Q4ExeDir   = $(if ($binKind -eq 'qdc') { $script:Q4BinQdc } else { $script:Q4Bin })
    $script:Q4Exe      = Join-Path $script:Q4ExeDir 'llama-server.exe'
    $script:Q4Models   = Join-Path $script:Q4Root 'models'
    $script:Q4Logs     = Join-Path $script:Q4Root 'logs'
    $script:Q4Dl       = Join-Path $script:Q4Root 'dl'
    $script:Q4PidFile  = Join-Path $script:Q4Root 'server.pid'
    $script:Q4State    = Join-Path $script:Q4Root 'server.state'
    $script:Q4Verified = Join-Path $script:Q4Root 'models.verified.txt'
    $script:Q4WinLocal = Join-Path $script:Q4Root 'win'
    $script:Q4Helper   = Join-Path $script:Q4WinLocal 'Q4Launch.exe'      # compiled from Q4Launch.cs on demand
    $script:Q4HelperHash = Join-Path $script:Q4WinLocal 'Q4Launch.src.sha256'

    # Junction/symlink escape guard (a textually clean path may still resolve elsewhere).
    Assert-Q4RootSafe

    # ---- identity constants (isolated from production) ----------------------
    $script:Q4Port         = 8001
    $script:Q4ExpectedGpus = 2       # this box: RTX 5070 Ti + RTX 3080; any other count fails closed
    $script:Q4MutexName    = 'Global\ModelServe-Qwen4-start'   # never the production name
    $script:Q4ApiVar       = 'QWEN4_API_KEY'                   # never LLAMA_API_KEY
    $script:Q4Alias        = 'qwen4-35b-a3b'
    # Device-order pin for THIS deployment (mirrors the production idea, own copy):
    # measured on this box 2026-11-29 that llama.cpp enumerates CUDA0 = the 5070 Ti.
    $script:Q4Cuda0MustContain = '5070 Ti'

    # ---- initial parameters (UNVALIDATED - README.md explains each) ---------
    $script:Q4Defaults = @{
        Ctx         = 32768   # low context: 47.4 GiB weights + KV must fit conservatively
        Ngl         = '99'    # offload as much as fits; remainder stays CPU/mmap
        LoadMode    = 'mmap'  # lazy mmap via --load-mode (replaces --mmap in this build)
        Spec        = 'none'  # MTP explicitly off
        Np          = 1       # one slot
        CacheRam    = 4096    # small RAM prompt cache; b12973 track: NO disk tier at all (qdc adds one)
        CacheDiskMax = 65536  # qdc track only: --cache-disk-max-size MiB per config dir (like production's 64 GiB cap)
        Jinja       = $true
        Timeout     = 900
        LogKeep     = 5
        GpuFloorMiB = 512     # required free VRAM per GPU before launch (fail closed)
    }

    # ---- pinned release assets (llama.cpp b12973, official) -----------------
    # Taken from the GitHub release API on 2026-12-04:
    #   https://api.github.com/repos/ggml-org/llama.cpp/releases/tags/b12973
    #   tag commit 59b716523f1ba73be12a9f0f51eb4c072b7fa523, published 2026-12-03T23:47:15Z
    # NOTE: upstream marks the release PRERELEASE. The sha256 is GitHub's reported asset
    # digest; install.ps1 verifies the downloaded bytes against it before use.
    $script:Q4Build = 'b12973'
    $script:Q4Cuda  = '13.5'   # Windows CUDA track moved 13.4 -> 13.5 between b11034 and b12973
    $script:Q4Assets = @(
        @{ File = 'llama-b12973-bin-win-cuda-13.5-x64.zip'
           Size = 234761071
           Sha256 = 'dc5f735d0804ce17ceae5bca3cf6becb22f165df28620ed6f343432ea2f67226'
           Url  = 'https://github.com/ggml-org/llama.cpp/releases/download/b12973/llama-b12973-bin-win-cuda-13.5-x64.zip' }
        @{ File = 'cudart-llama-bin-win-cuda-13.5-x64.zip'
           Size = 426314199
           Sha256 = 'c2bf4cc202bfbaaa7a0b75f5082457c3811326947bb216059b72839d844e9cba'
           Url  = 'https://github.com/ggml-org/llama.cpp/releases/download/b12973/cudart-llama-bin-win-cuda-13.5-x64.zip' }
    )

    # ---- pinned model shards (unsloth Qwen4-35B-A3B UD-Q6_K, 2 shards) ------
    # From https://huggingface.co/api/models/unsloth/Qwen4-35B-A3B-GGUF/tree/main?blobs=true
    # (LFS oid = sha256 of the file), fetched 2026-12-04. Files are flattened into Q4Models.
    $script:Q4Repo = 'unsloth/Qwen4-35B-A3B-GGUF'
    $script:Q4ModelFiles = @(
        @{ File = 'Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf'
           Size = 29186981984
           Sha256 = '51a62faf719e54096d462a20aa7cb8061213bc5a875c6ba59697461ad3cf52f4'
           Url  = 'https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q6_K/Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf' }
        @{ File = 'Qwen4-35B-A3B-UD-Q6_K-00002-of-00002.gguf'
           Size = 21760487616
           Sha256 = '537fac733dd303202d4d13e517fd27eb0726b4e6452a45ae6540fa5db067ba0e'
           Url  = 'https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q6_K/Qwen4-35B-A3B-UD-Q6_K-00002-of-00002.gguf' }
    )

    # ---- TEST SEAMS ----------------------------------------------------------
    # The start/stop gates consult these instead of the OS, so tests can exercise
    # refuse paths without a GPU, a running server or admin rights. Outside the
    # harness, any seam aborts the boot (they exist to TEST the guards, not bypass them).
    # The models seam replaces the manifest via JSON so verification is testable with
    # small files; it too is harness-only.
    $script:Q4TestSeamsActive = @()
    if ($env:QWEN4_TEST_FAKE_LLAMA)  { $script:Q4TestSeamsActive += 'QWEN4_TEST_FAKE_LLAMA' }
    if ($env:QWEN4_TEST_GPU_FREE)    { $script:Q4TestSeamsActive += 'QWEN4_TEST_GPU_FREE' }
    if ($env:QWEN4_TEST_PORT_OWNERS) { $script:Q4TestSeamsActive += 'QWEN4_TEST_PORT_OWNERS' }
    if ($env:QWEN4_TEST_PORT_FAIL)   { $script:Q4TestSeamsActive += 'QWEN4_TEST_PORT_FAIL' }
    if ($env:QWEN4_TEST_PORT_NOCMD)  { $script:Q4TestSeamsActive += 'QWEN4_TEST_PORT_NOCMD' }
    if ($env:QWEN4_TEST_MODELS_JSON) { $script:Q4TestSeamsActive += 'QWEN4_TEST_MODELS_JSON' }
    if ($env:QWEN4_TEST_SKIP_ASSETS) { $script:Q4TestSeamsActive += 'QWEN4_TEST_SKIP_ASSETS' }
    if ($env:QWEN4_TEST_CIM_FAIL)    { $script:Q4TestSeamsActive += 'QWEN4_TEST_CIM_FAIL' }
    if ($env:QWEN4_TEST_FLUSH_WAIT_MS) { $script:Q4TestSeamsActive += 'QWEN4_TEST_FLUSH_WAIT_MS' }
    if ($script:Q4TestSeamsActive.Count -and $env:QWEN4_TESTS_RUNNING -ne '1') {
        Write-Host ("refusing: test seams set in a normal run: " + ($script:Q4TestSeamsActive -join ', ')) -ForegroundColor Red
        Write-Host '  tests set QWEN4_TESTS_RUNNING=1; real boots must not use seams.' -ForegroundColor Red
        exit 2
    }
    if ($env:QWEN4_TEST_MODELS_JSON -and $env:QWEN4_TESTS_RUNNING -eq '1') {
        $parsed = ConvertFrom-Json $env:QWEN4_TEST_MODELS_JSON
        $script:Q4ModelFiles = @( foreach ($x in $parsed) {
            @{ File = ("" + $x.file); Size = [long]$x.size; Sha256 = ("" + $x.sha256);
               Url = $(if ($x.url) { "" + $x.url } else { '' }) }
        } )
    }

    $script:Q4Inited = $true
}

# ---- value allowlists (forwarded/passed args are data, never argv) ---------
# Every user-typed value that could reach the llama-server argv must match a strict
# pattern. The patterns forbid leading dashes, '--', quotes, spaces (where not meaningful)
# and control characters - so no argument can smuggle a flag, a secret or a newline.
$script:Q4ArgPatterns = @{
    Ngl       = '^(auto|all|[0-9]{1,3})$'
    Split     = '^[0-9]{1,4}(,[0-9]{1,4}){1,7}$'
    OvTensor  = '^[A-Za-z][A-Za-z0-9.*=,-]{0,127}$'
    Alias     = '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
    Kv        = '^(f16|q8_0|q4_0|q4_1|bf16)$'
    # (Bind has no pattern: serve.ps1 validates it with IPAddress.TryParse + the keyword policy)
}
# '' = valid; otherwise a human-readable refusal reason. Port has one extra rule:
# 8000 belongs to production and is refused here (collision guard, not convenience).
function Get-Q4ValueRefusal {
    param([string]$Name, $Value)
    switch ($Name) {
        'Ctx'      { if (([int]$Value) -lt 1024 -or ([int]$Value) -gt 1048576) { return "Ctx $Value outside 1024..1048576" }; return '' }
        'Port'     { $v = [int]$Value
                     if ($v -lt 1 -or $v -gt 65535) { return "Port $v outside 1..65535" }
                     if ($v -eq 8000) { return 'Port 8000 is the production server port (this deployment never uses it)' }
                     return '' }
        'CacheRam' { if (([int]$Value) -lt 0 -or ([int]$Value) -gt 1048576) { return "CacheRam $Value outside 0..1048576 MiB" }; return '' }
        'Batch'    { if (([int]$Value) -lt 0 -or ([int]$Value) -gt 65536) { return "Batch $Value outside 0..65536" }; return '' }
        'Ubatch'   { if (([int]$Value) -lt 0 -or ([int]$Value) -gt 65536) { return "Ubatch $Value outside 0..65536" }; return '' }
        'Timeout'  { if (([int]$Value) -lt 5 -or ([int]$Value) -gt 7200) { return "TimeoutSec $Value outside 5..7200" }; return '' }
        'SpecType' { if (@('none', 'draft-mtp') -notcontains ("" + $Value)) { return "SpecType '$Value' outside {none, draft-mtp}" }; return '' }
        'SpecNMax' { $v = [int]$Value
                     if ($v -lt 1 -or $v -gt 8) { return "SpecNMax $v outside 1..8" }
                     return '' }
        default {
            if ($null -eq $Value -or ("" + $Value) -eq '') { return '' }   # '' = not set
            $pat = $script:Q4ArgPatterns[$Name]
            if (-not $pat -and $Name -like 'Kv*') { $pat = $script:Q4ArgPatterns['Kv'] }
            if ($pat -and ("" + $Value) -notmatch $pat) {
                return ("{0} rejected by allowlist: {1}" -f $Name, ("" + $Value) -replace '[^A-Za-z0-9.,/=_*-]', '?')
            }
            return ''
        }
    }
}

# ---- junction / symlink guard ----------------------------------------------
# A textually isolated root is NOT enough: any component of the path, or of a child path,
# may be a junction/symlink pointing into the production tree (or anywhere else). Every
# script's Initialize call checks the root chain; install rechecks after creating dirs
# and before writing. .NET reports Unix symlinks as ReparsePoint too, so this is portable.
function Get-Q4ReparseOffenders {
    param([string[]]$Paths)
    $bad = @()
    foreach ($p in $Paths) {
        if (-not $p) { continue }
        $probe = $p
        $chain = @()
        while ($probe) {
            $chain = @($probe) + $chain
            $parent = Split-Path -Parent $probe
            if (-not $parent -or $parent -eq $probe) { break }
            $probe = $parent
        }
        foreach ($c in $chain) {
            if (-not (Test-Path -LiteralPath $c)) { continue }   # absent child: re-checked when it exists
            try {
                $it = Get-Item -LiteralPath $c -Force -ErrorAction Stop
                if (($it.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    if ($bad -notcontains $c) { $bad += $c }
                }
            } catch {
                if ($bad -notcontains $c) { $bad += ($c + ' (unreadable)') }   # fail closed
            }
        }
    }
    return $bad
}
function Assert-Q4RootSafe {
    param([switch]$IncludeChildren)
    $paths = @($script:Q4Root)
    if ($IncludeChildren) { $paths += @($script:Q4Bin, $script:Q4BinQdc, $script:Q4Cache, $script:Q4Models, $script:Q4Logs, $script:Q4Dl, $script:Q4WinLocal) }
    $bad = @(Get-Q4ReparseOffenders -Paths $paths)
    if ($bad.Count) {
        Write-Host 'refusing: the deployment root path passes through a reparse point (junction/symlink)' -ForegroundColor Red
        Write-Host '  or an unreadable component - isolation cannot be proven. Nothing was written:' -ForegroundColor Red
        foreach ($b in $bad) { Write-Host ("  " + $b) -ForegroundColor Red }
        exit 2
    }
}

# ---- shared bind resolution (ONE policy for serve.ps1 and start.ps1) --------
# Loopback (the default) or a literal dotted IPv4 only. keyword binds (wsl/lan/all/any) and
# anything that is not an IPv4 literal are refused HERE so start can validate before it
# ever launches, and serve re-validates at its own boundary. Returns:
#   @{ BindHost=..; Loopback=..; Keyword=$true; Reason='' }        (accepted)
#   @{ BindHost=$null; Reason='...' }                              (refusal reason)
function Resolve-Q4Bind {
    param([string]$Bind)
    $b = ("" + $Bind).Trim().ToLowerInvariant()
    if ($b -eq '' -or $b -eq 'loopback' -or $b -match '^127(\.[0-9]{1,3}){3}$') {
        return [pscustomobject]@{ BindHost = '127.0.0.1'; Loopback = $true; Reason = '' }
    }
    if ($b -match '^(wsl|lan|all|any)$') {
        return [pscustomobject]@{ BindHost = $null; Loopback = $false; Keyword = $true
            Reason = 'keyword bind is out of scope (loopback or literal IPv4 only)' }
    }
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($b, [ref]$ip) -or $ip.AddressFamily -ne 'InterNetwork') {
        return [pscustomobject]@{ BindHost = $null; Loopback = $false; Reason = 'not loopback and not an IPv4 literal' }
    }
    return [pscustomobject]@{ BindHost = $b; Loopback = $false; Reason = '' }
}

# ---- plain filesystem path (strip PowerShell provider qualification) ----------
# Resolve-Path / PathInfo stringify UNC paths as 'Microsoft.PowerShell.Core\FileSystem::\\...'.
# That string is fine for PowerShell cmdlets but a NATIVE exe (csc.exe) receives it literally
# and fails CS2001 (source not found). Normalize to a plain provider path before any native
# invocation. Works for UNC, local, relative, and already-plain paths alike.
function Get-Q4PlainPath {
    param([string]$Path)
    if (-not $Path) { return $Path }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

# ---- download accounting (resume-aware, used by install.ps1) ----------------
# 'complete' (size matches; caller must still hash-verify), 'resume' (partial: fetch the
# REMAINING bytes with curl -C -, never restart blindly), 'absent', 'oversize' (cannot be
# resumed - corrupted beyond the manifest size, replace from zero), 'invalid'.
function Get-Q4TransferPlan {
    param([long]$Have, [long]$Want)
    if ($Want -le 0) { return 'invalid' }
    if ($Have -gt $Want) { return 'oversize' }
    if ($Have -eq $Want) { return 'complete' }
    if ($Have -le 0) { return 'absent' }
    return 'resume'
}

# ---- every path this deployment reads or writes, files included -------------
# A junction anywhere in the chain - including AT a leaf FILE (state file, stamp, a shard,
# a log rotation target, a cached archive) - can point the byte-level work at anything on
# the machine, so the guard takes file paths too, not only directories.
function Get-Q4ManagedPaths {
    param([switch]$WithLogs)
    $p = @($script:Q4Root, $script:Q4Bin, $script:Q4Models, $script:Q4Logs, $script:Q4Dl,
           $script:Q4WinLocal, $script:Q4PidFile, $script:Q4State, $script:Q4Verified, $script:Q4Exe,
           $script:Q4Helper, $script:Q4HelperHash,
           $script:Q4BinQdc, (Join-Path $script:Q4BinQdc 'llama-server.exe'), $script:Q4Cache)
    foreach ($m in $script:Q4ModelFiles) { $p += (Join-Path $script:Q4Models $m.File) }
    foreach ($a in $script:Q4Assets) { $p += (Join-Path $script:Q4Dl $a.File) }
    if ($WithLogs) {
        foreach ($n in @('server.out.log', 'server.err.log', 'wrapper.out.log', 'wrapper.err.log')) {
            $f = Join-Path $script:Q4Logs $n
            $p += $f
            for ($i = 1; $i -le [int]$script:Q4Defaults.LogKeep; $i++) { $p += ("{0}.{1}" -f $f, $i) }
        }
    }
    return $p
}
function Assert-Q4TreeSafe {
    param([switch]$WithLogs)
    $bad = @(Get-Q4ReparseOffenders -Paths (Get-Q4ManagedPaths -WithLogs:$WithLogs))
    if ($bad.Count) {
        Write-Host 'refusing: a managed file or directory of this deployment is (or lives under)' -ForegroundColor Red
        Write-Host '  a reparse point / unreadable component - the bytes touched would not be the' -ForegroundColor Red
        Write-Host '  ones isolation promised. Offenders:' -ForegroundColor Red
        foreach ($b in $bad) { Write-Host ("  " + $b) -ForegroundColor Red }
        exit 2
    }
}

# ---- launch ownership (serve must be started BY start, not by hand) ---------
# start.ps1 writes a fresh nonce into server.state BEFORE spawning the child and passes the
# same nonce as -RunToken. serve.ps1 (real boot only) requires: nonce matches the CURRENT
# state file, serve_pid is its OWN PID, its own creation ticks match the record, its live
# CIM parent equals owner_pid, and the owner is alive with its recorded ticks. A copied
# token fails the self-PID leg; a direct serve.cmd boot fails the token leg.
function New-Q4RunToken { return [Guid]::NewGuid().ToString('N') }

# ---- helpers (own copies; the production functions are not imported) -------

# The shell to spawn child script runs with: powershell.exe on Windows, the running
# pwsh elsewhere (keeps -DryRun and the test harness usable off-Windows).
function Get-Q4SelfShell {
    if ($env:QWEN4_SELF_PS) { return $env:QWEN4_SELF_PS }
    if ($env:OS -eq 'Windows_NT') { return 'powershell.exe' }
    $me = Get-Process -Id $PID -ErrorAction SilentlyContinue
    if ($me -and $me.Path) { return $me.Path }
    return 'pwsh'
}

# Run a native exe, returning stdout AND stderr as plain strings.
# Native stderr under ErrorActionPreference='Stop' is a script-killing ErrorRecord
# on Windows PowerShell 5.1, so the preference is lowered for the call (same trap
# the production tree documents; the lesson, not the file, is what is reused).
function Get-Q4Native {
    param([string]$Exe, [string[]]$Arguments = @())
    $prev = $ErrorActionPreference
    $script:ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @Arguments 2>&1
        return @($out | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message }
            else { [string]$_ }
        })
    } finally { $script:ErrorActionPreference = $prev }
}

# Pure help-text matcher so the regex is unit-testable without a binary.
# Matches a flag at line start or after a comma in a combined definition line.
function Test-Q4HelpHasFlag {
    param([string]$HelpText, [string]$Flag)
    return (("" + $HelpText) -match ('(?m)(^\s*|,\s*)' + [regex]::Escape($Flag) + '($|\s|,)'))
}

$script:Q4HelpCache = @{}
function Test-Q4FlagSupport {
    param([string]$Exe, [string]$Flag)
    if (-not (Test-Path -LiteralPath $Exe)) { return 'exe absent' }
    if (-not $script:Q4HelpCache.ContainsKey($Exe)) {
        $script:Q4HelpCache[$Exe] = (Get-Q4Native -Exe $Exe -Arguments @('--help')) -join "`n"
    }
    if (Test-Q4HelpHasFlag -HelpText $script:Q4HelpCache[$Exe] -Flag $Flag) { return 'supported' }
    return ('NO (no {0} in --help)' -f $Flag)
}

# Health via curl.exe (bounded -m, unlike IWR on 5.1). Mirrors the production lesson.
function Get-Q4Health {
    param([string]$Host_ = '127.0.0.1', [int]$Port = 8001, [int]$TimeoutSec = 10)
    if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
        $out = & curl.exe -s -m "$TimeoutSec" ('http://{0}:{1}/health' -f $Host_, $Port) 2>$null
        if ($out) { return ($out -join '') }
        return $null
    }
    try {
        return (Invoke-WebRequest -UseBasicParsing -TimeoutSec $TimeoutSec `
                -Uri ('http://{0}:{1}/health' -f $Host_, $Port)).Content
    } catch { return $null }
}

# API key: from the environment only, never argv. Own variable name so this tree
# cannot pick up (or rotate out) the production key by accident.
function Get-Q4ApiKey {
    foreach ($scope in @('Process', 'User', 'Machine')) {
        $v = [Environment]::GetEnvironmentVariable($script:Q4ApiVar, $scope)
        if ($v) { return [pscustomobject]@{ Value = $v; Scope = $scope } }
    }
    return $null
}

# Telemetry fail-closed. b12973 has no telemetry code in common/, but the guard is kept
# for any build swap: the child env forces GGML_NO_TELEMETRY=1, and ANY opt-in token found
# in the Process/User/Machine scopes aborts the boot (names reported, values never).
function Get-Q4TelemetryOffenders {
    $bad = @()
    foreach ($name in @('GGML_KQNET_PUBLIC_TOKEN')) {
        foreach ($scope in @('Process', 'User', 'Machine')) {
            if ([Environment]::GetEnvironmentVariable($name, $scope)) { $bad += ("{0} ({1} scope)" -f $name, $scope) }
        }
    }
    return $bad
}

# ---- shared mutex (start / stop / serve-launch / install / check) ------------
# ONE lock for every lifecycle decision. AbandonedMutexException means the previous
# owner DIED holding it - and the wait ACQUIRED ownership anyway. It is never treated
# as a failed wait: the caller gets Held=$true + Abandoned=$true and must recover
# conservatively (no stale-state clearing, no boot under a suspicious lock). The lock
# is ALWAYS released via Exit-Q4Mutex in a finally block.
function Enter-Q4Mutex {
    param([int]$TimeoutMs = 10000)
    $m = New-Object System.Threading.Mutex($false, $script:Q4MutexName)
    $held = $false; $abandoned = $false
    try { $held = $m.WaitOne($TimeoutMs) }
    catch [System.Threading.AbandonedMutexException] { $held = $true; $abandoned = $true }
    catch { $held = $false }
    if (-not $held) {
        $m.Dispose()
        return [pscustomobject]@{ Held = $false; Abandoned = $false; Mutex = $null }
    }
    return [pscustomobject]@{ Held = $true; Abandoned = $abandoned; Mutex = $m }
}
function Exit-Q4Mutex {
    param($Lock)
    if ($Lock -and $Lock.Held -and $Lock.Mutex) {
        try { $Lock.Mutex.ReleaseMutex() } catch { }
        try { $Lock.Mutex.Dispose() } catch { }
    }
}

# ---- process identity ------------------------------------------------------
# PID alone is not identity (Windows reuses PIDs); creation time is. Same principle as
# production, own implementation, own state file. 'unreadable' is NEVER 'gone': an
# identity that cannot be read is ambiguous and blocks every decision that needs it.

function Get-Q4SelfTicks {
    $p = [System.Diagnostics.Process]::GetCurrentProcess()
    try { return $p.StartTime.ToUniversalTime().Ticks } finally { $p.Dispose() }
}

function Get-Q4Ticks {
    param([int]$ProcId)
    $p = [System.Diagnostics.Process]::GetProcessById($ProcId)
    try { return $p.StartTime.ToUniversalTime().Ticks } finally { $p.Dispose() }
}

# States: ok (live, ticks match, handle held) | gone (provably exited/absent) |
# reused (PID alive but creation time differs) | unreadable (identity unobtainable -
# AMBIGUOUS, never treated as gone). The returned handle is the identity anchor: once
# opened with matching creation ticks, PID reuse cannot retarget it.
function Open-Q4Process {
    param([int]$ProcId, [long]$Ticks)
    if ($ProcId -le 0) { return [pscustomobject]@{ State = 'gone'; Proc = $null } }
    $p = $null
    try { $p = [System.Diagnostics.Process]::GetProcessById($ProcId) }
    catch [System.ArgumentException] { return [pscustomobject]@{ State = 'gone'; Proc = $null } }
    catch { return [pscustomobject]@{ State = 'unreadable'; Proc = $null } }
    $st = $null
    try { $st = $p.StartTime.ToUniversalTime().Ticks } catch { }
    if ($null -eq $st) { $p.Dispose(); return [pscustomobject]@{ State = 'unreadable'; Proc = $null } }
    if ($st -ne $Ticks) { $p.Dispose(); return [pscustomobject]@{ State = 'reused'; Proc = $null } }
    $exited = $false
    try { $exited = $p.HasExited } catch { $p.Dispose(); return [pscustomobject]@{ State = 'unreadable'; Proc = $null } }
    if ($exited) { $p.Dispose(); return [pscustomobject]@{ State = 'gone'; Proc = $null } }
    return [pscustomobject]@{ State = 'ok'; Proc = $p }
}

# ---- server.state: sentinel + strict schema + atomic write ------------------
# Read-Q4State returns Status: absent | ok | corrupt | unreadable. A corrupt, legacy
# (pre-sentinel) or unreadable state is NEVER overwritten or deleted by any script -
# callers refuse and preserve it for deliberate manual resolution.
$script:Q4StateSentinel = '# qwen4 server.state v1'
function ConvertFrom-Q4StateLines {
    param([string[]]$Lines)
    # returns @{ Ok=$bool; State=$hashtable; Reason='' } - pure, unit-testable
    $r = @{ Ok = $false; State = $null; Reason = '' }
    if (-not $Lines -or $Lines.Count -lt 2) { $r.Reason = 'empty or truncated'; return $r }
    if (("" + $Lines[0]).TrimEnd("`r") -ne $script:Q4StateSentinel) { $r.Reason = 'sentinel missing (legacy or foreign file)'; return $r }
    $h = @{}
    $req = @('run_token','owner_pid','owner_ticks','serve_pid','serve_ticks','server_pid','server_ticks','port')
    $opt = @('bind','exe','model_dir','started')
    for ($i = 1; $i -lt $Lines.Count; $i++) {
        $l = ("" + $Lines[$i]).TrimEnd("`r")
        if ($l -eq '') { continue }
        if ($l -notmatch '^([a-z_]+)=(.*)$') { $r.Reason = "malformed line $($i+1)"; return $r }
        $k = $matches[1]; $v = $matches[2]
        if ($h.ContainsKey($k)) { $r.Reason = "duplicate key '$k'"; return $r }
        if ($k -notin ($req + $opt)) { $r.Reason = "unknown key '$k'"; return $r }
        $h[$k] = $v
    }
    foreach ($k in $req) { if (-not $h.ContainsKey($k)) { $r.Reason = "missing key '$k'"; return $r } }
    if ($h['run_token'] -notmatch '^[0-9a-f]{32}$') { $r.Reason = 'run_token not 32-hex'; return $r }
    foreach ($k in @('owner_pid','serve_pid','server_pid')) {
        $tk = $k -replace '_pid$', '_ticks'
        $v = 0
        if (-not [int]::TryParse($h[$k], [ref]$v) -or $v -lt 0) { $r.Reason = "$k not a non-negative int"; return $r }
        $t = [long]0
        if (-not [long]::TryParse($h[$tk], [ref]$t) -or $t -lt 0) { $r.Reason = "$tk not a non-negative long"; return $r }
        if (($v -gt 0 -and $t -le 0) -or ($v -eq 0 -and $t -ne 0)) { $r.Reason = "$k/ticks pairing violated"; return $r }
        $h[$k] = $v; $h[$tk] = $t
    }
    $pv = 0
    if (-not [int]::TryParse($h['port'], [ref]$pv) -or $pv -lt 1 -or $pv -gt 65535) { $r.Reason = 'port outside 1..65535'; return $r }
    $h['port'] = $pv
    if ($h['serve_pid'] -gt 0 -and $h['owner_pid'] -le 0) { $r.Reason = 'serve recorded without owner'; return $r }
    if ($h['server_pid'] -gt 0 -and $h['serve_pid'] -le 0) { $r.Reason = 'server recorded without wrapper'; return $r }
    if ($h.ContainsKey('bind') -and $h['bind'] -notmatch '^[0-9]{1,3}(\.[0-9]{1,3}){3}$') { $r.Reason = 'bind not an IPv4 literal'; return $r }
    foreach ($k in @('exe','model_dir','started')) {
        if ($h.ContainsKey($k) -and ($h[$k] -eq '' -or $h[$k] -match '[\r\n\x00-\x1f]')) { $r.Reason = "$k empty or control chars"; return $r }
    }
    $r.Ok = $true; $r.State = $h
    return $r
}
function Read-Q4State {
    if (-not (Test-Path -LiteralPath $script:Q4State)) { return [pscustomobject]@{ Status = 'absent'; State = $null; Reason = '' } }
    $lines = $null
    try { $lines = @(Get-Content -LiteralPath $script:Q4State -ErrorAction Stop) }
    catch { return [pscustomobject]@{ Status = 'unreadable'; State = $null; Reason = $_.Exception.Message } }
    $p = ConvertFrom-Q4StateLines -Lines $lines
    if (-not $p.Ok) { return [pscustomobject]@{ Status = 'corrupt'; State = $null; Reason = $p.Reason } }
    return [pscustomobject]@{ Status = 'ok'; State = $p.State; Reason = '' }
}
function Write-Q4State {
    param([hashtable]$S)
    # validate BEFORE writing: an invalid state must never reach disk
    $lines = @($script:Q4StateSentinel) + @($S.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $S[$_] })
    $p = ConvertFrom-Q4StateLines -Lines $lines
    if (-not $p.Ok) { throw "Write-Q4State refused invalid state: $($p.Reason)" }
    # atomic: tmp file in the same directory, then ReplaceFile/Move (same volume)
    $tmp = $script:Q4State + '.tmp-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    try {
        Set-Content -LiteralPath $tmp -Value $lines -Encoding ASCII -ErrorAction Stop
        if (Test-Path -LiteralPath $script:Q4State) { [System.IO.File]::Replace($tmp, $script:Q4State, [NullString]::Value) }
        else { [System.IO.File]::Move($tmp, $script:Q4State) }
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw
    }
}

# True when $ExePath lives under this deployment's canonical root. This is the hard
# boundary stop and cleanup use: a process whose image is anywhere else (production, other
# tools) is never signalled by these scripts. Separator-agnostic so fixtures work either OS.
function Test-Q4PathUnderRoot {
    param([string]$ExePath)
    if (-not $ExePath) { return $false }
    $root = ("" + $script:Q4Root).TrimEnd('\', '/')
    $p = "" + $ExePath
    return ($p.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $p.StartsWith($root + '/', [StringComparison]::OrdinalIgnoreCase))
}

# Does this argv belong to OUR server? The port (as recorded in server.state, not the
# config default) AND this root's model dir must appear, and it must be a serving command
# (probes --help/--list-devices excluded, as production learned).
function Test-Q4ServingArgv {
    param([string]$CmdLine, [int]$Port = 0)
    if (-not $CmdLine) { return $false }
    $t = ' ' + $CmdLine + ' '
    if ($t -match '\s--help\s|\s--list-devices\s') { return $false }
    if (-not ($t -match '\s(--port|-p)\s(\d+)')) { return $false }
    if ($Port -and [int]$matches[2] -ne $Port) { return $false }
    $modelOk = ("" + $t).IndexOf($script:Q4Models, [StringComparison]::OrdinalIgnoreCase) -ge 0
    return ($modelOk -and $t -match '\s(-m|--model)\s')
}

# ---- STRICT process inventory ------------------------------------------------
# A failed CIM query is AMBIGUOUS, never empty: every consumer must fail closed on
# Ok=$false instead of concluding "no processes". The old -ErrorAction SilentlyContinue
# pattern turned a broken WMI into a clean bill of health - exactly the review finding.
# Returns @{ Ok; Procs=@(Pid,ParentPid,Name,ExePath,CommandLine); Reason }.
function Get-Q4ProcessInventory {
    if ($env:QWEN4_TEST_CIM_FAIL -and $env:QWEN4_TESTS_RUNNING -eq '1') {
        return @{ Ok = $false; Procs = @(); Reason = 'test seam: CIM failure simulated' }
    }
    if ($env:OS -ne 'Windows_NT') { return @{ Ok = $false; Procs = @(); Reason = 'process inventory requires Windows CIM' } }
    $all = $null
    try { $all = @(Get-CimInstance Win32_Process -ErrorAction Stop) }
    catch { return @{ Ok = $false; Procs = @(); Reason = ('Win32_Process query failed: ' + $_.Exception.Message) } }
    $out = @()
    foreach ($c in $all) {
        # NOTE: CIM CreationDate is DMTF with MICROSECOND precision; .NET process ticks
        # are 100ns. CreatedTicks is therefore truncated - compare at that precision
        # (see Invoke-Q4VerifiedTeardown), never for exact equality with handle ticks.
        $out += [pscustomobject]@{ Pid = [int]$c.ProcessId; ParentPid = [int]$c.ParentProcessId; Name = "" + $c.Name;
                                   ExePath = "" + $c.ExecutablePath; CommandLine = "" + $c.CommandLine;
                                   CreatedTicks = $(try { $c.CreationDate.ToUniversalTime().Ticks } catch { 0 }) }
    }
    return @{ Ok = $true; Procs = $out; Reason = '' }
}

# llama-server processes visible to this deployment, STRICT: returns the same
# @{ Ok; Procs; Reason } shape - a failed inventory is never an empty server list.
# The check is deliberately WIDER than our own tree: the deployment must refuse to
# start while production or any other llama-server runs. Procs carry Pid, ExePath,
# CommandLine (CommandLine is for SELF-recognition only - never printed, foreign argv
# can contain anything).
function Get-Q4RunningLlamaServers {
    param($Inventory)
    if ($env:QWEN4_TEST_FAKE_LLAMA) {
        $out = @()
        foreach ($e in ($env:QWEN4_TEST_FAKE_LLAMA -split '\|')) {
            $p = $e -split ';', 3
            if ($p.Count -ge 2) {
                $out += [pscustomobject]@{ Pid = [int]$p[0]; ExePath = $p[1]; CommandLine = $(if ($p.Count -ge 3) { $p[2] } else { '' }) }
            }
        }
        return @{ Ok = $true; Procs = $out; Reason = '' }
    }
    if (-not $Inventory) { $Inventory = Get-Q4ProcessInventory }
    if (-not $Inventory.Ok) { return @{ Ok = $false; Procs = @(); Reason = $Inventory.Reason } }
    return @{ Ok = $true; Procs = @($Inventory.Procs | Where-Object { $_.Name -ieq 'llama-server.exe' }); Reason = '' }
}

# PIDs listening on $Port - STRICT result object @{ Ok; Owners=@(pids); Reason }.
# A missing Get-NetTCPConnection or a FAILED query (ANY error, ANY category) is Ok=$false
# (unreadable - never "free"); consumers must refuse. The ONLY thing that proves "free" is
# a SUCCESSFUL snapshot of ALL listeners (-State Listen, never filtered by port) with no
# row for $Port, filtered locally. The old code treated every ObjectNotFound as the benign
# no-listener case - WRONG, and measured on this box 2026-12-04 (WinPS 5.1, non-elevated):
# a port-filtered query for a genuinely free port throws ObjectNotFound/CimJobException/
# CmdletizationQuery_NotFound,Get-NetTCPConnection, but a command that cannot be found or
# loaded (broken NetTCPIP module) throws the SAME ObjectNotFound category
# (CommandNotFoundException). Category alone cannot distinguish "provably free" from
# "cannot query at all", so no error is ever read as free here. Consequence accepted by
# design: a machine with ZERO listening sockets no-matches even the unfiltered query and
# reports unreadable (fail closed). Test seams (harness-only): PORT_OWNERS lists pids;
# PORT_FAIL simulates a failed query; PORT_NOCMD simulates the missing command.
function Get-Q4PortOwners {
    param([int]$Port, [int]$Tries = 1)
    if ($env:QWEN4_TEST_PORT_OWNERS) {
        return @{ Ok = $true; Owners = @($env:QWEN4_TEST_PORT_OWNERS -split ';' | Where-Object { $_ } | ForEach-Object { [int]$_ }); Reason = '' }
    }
    if ($env:QWEN4_TESTS_RUNNING -eq '1' -and $env:QWEN4_TEST_PORT_FAIL) {
        return @{ Ok = $false; Owners = @(); Reason = 'test seam: port query failure simulated' }
    }
    if ($env:QWEN4_TESTS_RUNNING -eq '1' -and $env:QWEN4_TEST_PORT_NOCMD) {
        return @{ Ok = $false; Owners = @(); Reason = 'Get-NetTCPConnection unavailable - cannot prove port state' }
    }
    if ($env:OS -ne 'Windows_NT') { return @{ Ok = $false; Owners = @(); Reason = 'port query requires Windows Get-NetTCPConnection' } }
    if (-not (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)) {
        return @{ Ok = $false; Owners = @(); Reason = 'Get-NetTCPConnection unavailable - cannot prove port state' }
    }
    for ($t = 0; $t -lt $Tries; $t++) {
        $rows = $null
        try {
            # full listener snapshot, NO LocalPort filter: a filtered query that matches
            # nothing surfaces as a no-match error (see above); a successful snapshot is
            # complete evidence for every port at once.
            $rows = @(Get-NetTCPConnection -State Listen -ErrorAction Stop)
        } catch {
            return @{ Ok = $false; Owners = @(); Reason = ('Get-NetTCPConnection failed [{0}/{1}]: {2}' -f `
                $_.CategoryInfo.Category, $_.FullyQualifiedErrorId, $_.Exception.Message) }
        }
        $o = @($rows | Where-Object { [int]$_.LocalPort -eq $Port } | ForEach-Object { [int]$_.OwningProcess } | Sort-Object -Unique)
        if ($o.Count) { return @{ Ok = $true; Owners = $o; Reason = '' } }
        if ($t + 1 -lt $Tries) { Start-Sleep -Seconds 1 }
    }
    return @{ Ok = $true; Owners = @(); Reason = '' }
}

# Free VRAM per GPU in MiB, or $null when it cannot be TRUSTED (fail closed upstream).
# Strict by review: a nonzero nvidia-smi exit, any malformed row, or a GPU count that
# differs from $script:Q4ExpectedGpus all return $null - partial or garbage readings can
# never satisfy the 512 MiB gate. The test seam is parsed with the same rigor.
function Get-Q4GpuFreeMiB {
    $raw = ''
    if ($env:QWEN4_TEST_GPU_FREE) { $raw = "" + $env:QWEN4_TEST_GPU_FREE }
    else {
        if ($env:OS -ne 'Windows_NT') { return $null }
        $prev = $ErrorActionPreference; $script:ErrorActionPreference = 'Continue'
        try {
            $q = & nvidia-smi.exe --query-gpu=memory.free --format=csv,noheader,nounits 2>$null
            $code = $LASTEXITCODE
        } catch { return $null } finally { $script:ErrorActionPreference = $prev }
        if ($code -ne 0 -or -not $q) { return $null }
        $raw = ($q -join ';')
    }
    $vals = @()
    foreach ($piece in ($raw -split ';')) {
        $t = ("" + $piece).Trim()
        if ($t -eq '') { continue }
        $v = 0
        if (-not [int]::TryParse($t, [ref]$v)) { return $null }        # malformed entry
        if ($v -lt 0) { return $null }
        $vals += $v
    }
    if ($vals.Count -ne [int]$script:Q4ExpectedGpus) { return $null } # wrong GPU count
    return $vals
}

# ---- model verification (no blind promotion) --------------------------------
# serve/start trust a shard ONLY when: it exists, its size equals the pinned manifest size,
# and models.verified.txt carries the same size + MTime and the sha256 recorded at verify
# time. The full SHA-256 is computed by install.ps1 -VerifyModels (minutes for 47 GiB), not
# by every boot; serve re-probes cheaply and defers to -VerifyModels on any drift.
function Get-Q4VerifiedStamp {
    if (-not (Test-Path -LiteralPath $script:Q4Verified)) { return $null }
    $cur = $null; $h = @{}
    foreach ($l in (Get-Content -LiteralPath $script:Q4Verified -ErrorAction SilentlyContinue)) {
        if ($l -match '^\[file (.*)\]$') {
            if ($cur -and $cur.file) { $h[$cur.file] = $cur }
            $cur = @{}
        } elseif ($l -match '^(file|size|mtime_ticks|sha256)=(.*)$') {
            if ($null -ne $cur) { $cur[$matches[1]] = $matches[2] }
        }
    }
    if ($cur -and $cur.file) { $h[$cur.file] = $cur }
    return $h
}

function Write-Q4VerifiedStamp {
    param([array]$Entries)   # @{ file=..; size=..; mtime_ticks=..; sha256=.. }
    $lines = @('# qwen4 models verified by install.ps1 -VerifyModels; serve refuses on any drift')
    foreach ($e in $Entries) {
        $lines += ('[file {0}]' -f $e.file)
        $lines += ('file={0}'   -f $e.file)
        $lines += ('size={0}'   -f $e.size)
        $lines += ('mtime_ticks={0}' -f $e.mtime_ticks)
        $lines += ('sha256={0}' -f $e.sha256)
    }
    Set-Content -LiteralPath $script:Q4Verified -Value $lines -Encoding ASCII
}

# 'ok' | 'missing:<file>' | 'size:<file>' | 'unverified:<file>' | 'stale:<file>'
function Test-Q4ModelsVerified {
    $st = Get-Q4VerifiedStamp
    foreach ($m in $script:Q4ModelFiles) {
        $p = Join-Path $script:Q4Models $m.File
        if (-not (Test-Path -LiteralPath $p)) { return ('missing:' + $m.File) }
        $len = (Get-Item -LiteralPath $p).Length
        if ($len -ne [long]$m.Size) { return ('size:' + $m.File) }
        if (-not $st -or -not $st[$m.File]) { return ('unverified:' + $m.File) }
        $e = $st[$m.File]
        if ([long]$e.size -ne $len) { return ('stale:' + $m.File) }
        if ((Get-Item -LiteralPath $p).LastWriteTimeUtc.Ticks -ne [long]$e.mtime_ticks) { return ('stale:' + $m.File) }
        if (("" + $e.sha256).ToLowerInvariant() -ne ("" + $m.Sha256).ToLowerInvariant()) { return ('stale:' + $m.File) }
    }
    return 'ok'
}

# CIM process info, STRICT tri-state: ok | gone (query succeeded, no such process) |
# unreadable (query failed / unsupported - AMBIGUOUS, never conflated with gone).
function Get-Q4ProcInfo {
    param([int]$ProcId)
    if ($env:QWEN4_TEST_CIM_FAIL -and $env:QWEN4_TESTS_RUNNING -eq '1') { return [pscustomobject]@{ Status = 'unreadable'; Info = $null } }
    if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) { return [pscustomobject]@{ Status = 'unreadable'; Info = $null } }
    $c = $null
    try { $c = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcId" -ErrorAction Stop }
    catch { return [pscustomobject]@{ Status = 'unreadable'; Info = $null } }
    if (-not $c) { return [pscustomobject]@{ Status = 'gone'; Info = $null } }
    return [pscustomobject]@{ Status = 'ok'; Info = $c }
}

# UTC Int64 ticks from a Win32_Process CIM row, or 0 when unknown / untrustworthy. The
# DMTF CIM_DateTime arrives as a DateTime; only a Local or Utc Kind converts safely to UTC
# (an Unspecified Kind would silently assume the machine's zone and give a WRONG ordering),
# so an untrustworthy Kind is reported as unknown (0). Callers reject a stale edge only when
# BOTH sides are known, so an unknown never changes an existing verdict. Both sides of every
# comparison here are CIM rows (microsecond precision, same source), so no handle-time /
# CIM-time truncation is needed; had we mixed a .NET handle time we would floor-divide BOTH
# by 10 (integer arithmetic) to compare at microsecond precision (see Invoke-Q4VerifiedTeardown).
function Get-Q4CreatedTicksFromCim {
    param($CimInstance)
    try {
        $dt = $CimInstance.CreationDate
        if ($null -eq $dt) { return [long]0 }
        if ($dt -isnot [datetime]) { return [long]0 }
        if ($dt.Kind -eq ([System.DateTimeKind]::Unspecified)) { return [long]0 }
        return $dt.ToUniversalTime().Ticks
    } catch { return [long]0 }
}

# Parentage: is $ProcId a descendant of $AncestorPid (bounded walk)? Tri-state:
# 'yes' | 'no' | 'unreadable'. An unreadable step is AMBIGUOUS - callers must block,
# never conclude 'no'. Used before every kill beyond the direct wrapper identity.
# PID-reuse defense (measured: a reused conhost PID made yesterday's NortonUtilitiesUI
# processes look like our descendants): on EVERY upward hop, including the final hop to
# the ancestor, skip an edge the parent is strictly NEWER than the child it names (a
# parent is created before its child). Both timestamps come from Win32_Process CIM so
# they are directly comparable; equal or unknown values keep the current behaviour.
function Test-Q4DescendantOf {
    param([int]$ProcId, [int]$AncestorPid)
    if ($AncestorPid -le 0 -or $ProcId -eq $AncestorPid) { return 'no' }
    $cur = $ProcId
    $prevTicks = [long]0   # creation ticks of the node BELOW this edge (0 = unknown)
    for ($i = 0; $i -lt 6 -and $cur -gt 0; $i++) {
        $r = Get-Q4ProcInfo $cur
        if ($r.Status -eq 'unreadable') { return 'unreadable' }
        if ($r.Status -ne 'ok') { return 'no' }
        $ct = Get-Q4CreatedTicksFromCim $r.Info
        if ($i -gt 0 -and $ct -gt 0 -and $prevTicks -gt 0 -and $ct -gt $prevTicks) { return 'no' }
        $pp = [int]$r.Info.ParentProcessId
        if ($pp -eq $AncestorPid) {
            # final hop: verify the edge against the ancestor's OWN CIM row; unreadable stays
            # AMBIGUOUS ('unreadable'), equal/unknown keeps the current 'yes'.
            $ar = Get-Q4ProcInfo $AncestorPid
            if ($ar.Status -eq 'unreadable') { return 'unreadable' }
            if ($ar.Status -eq 'ok') {
                $at = Get-Q4CreatedTicksFromCim $ar.Info
                if ($ct -gt 0 -and $at -gt 0 -and $at -gt $ct) { return 'no' }
            }
            return 'yes'
        }
        $cur = $pp
        $prevTicks = $ct
    }
    return 'no'
}

# ---- descendant verdict (fail-closed cleanup decision, pure + testable) -----
# Called by Invoke-Q4VerifiedTeardown (lifecycle.ps1) with the processes that are STILL
# ALIVE as descendants of the verified wrapper after the kill pass. Principle (review):
# anything that cannot be PROVEN innocent blocks the cleanup - an unreadable argv/path is
# exactly how a surviving llama-server child hides from an argv-filtered scan. Returns:
#   @{ Block=$bool; Reasons=@(...); KillablePs=@(pids) }
# Killable: a powershell.exe running OUR serve.ps1 from OUR root, or OUR Q4Launch.exe
# helper from OUR root (identity provable in both cases).
# Ignored: conhost.exe (console helper, dies with the console, never a server).
# Everything else that survives - llama-named, under-root, unreadable, unknown - blocks.
function Get-Q4DescendantVerdict {
    param([array]$Procs, [string]$RootPath, [string]$ScriptDir = '')
    if (-not $ScriptDir -and $script:Q4ScriptDir) { $ScriptDir = $script:Q4ScriptDir }
    $r = @{ Block = $false; Reasons = @(); KillablePs = @() }
    foreach ($c in $Procs) {
        $name = "" + $c.Name
        $cmd = "" + $c.CommandLine
        $path = "" + $c.ExePath
        if ($name -ieq 'llama-server.exe') {
            $r.Block = $true
            $r.Reasons += ("llama-server.exe pid {0} still alive (path='{1}', argv={2}) - cannot prove the server is gone" -f `
                $c.Pid, $(if ($path) { $path } else { 'UNREADABLE' }), $(if ($cmd) { 'present' } else { 'UNREADABLE' }))
        }
        elseif ($name -ieq 'Q4Launch.exe') {
            # our own native-launch helper: killable only when provably from THIS root
            if ($path -and $cmd -and (Test-Q4PathUnderRoot $path) -and
                ($cmd.IndexOf($RootPath, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                $r.KillablePs += [int]$c.Pid
            } else { $r.Block = $true; $r.Reasons += ("Q4Launch.exe pid {0} cannot be attributed to this root - unattributable" -f $c.Pid) }
        }
        elseif ($name -ieq 'powershell.exe' -and $cmd -match 'serve\.ps1' -and $path -and $cmd) {
            $fromHere = ($cmd.IndexOf($RootPath, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                        ($ScriptDir -and $cmd.IndexOf($ScriptDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)
            if ($fromHere -and
                ((Test-Q4PathUnderRoot $path) -or ($path -imatch '(?i)powershell\.exe$'))) {
                $r.KillablePs += [int]$c.Pid          # our own serve wrapper child: killable
            } else { $r.Block = $true; $r.Reasons += ("powershell.exe pid {0} runs serve.ps1 but not from this root - unattributable" -f $c.Pid) }
        }
        elseif ($name -ieq 'conhost.exe') { }
        else {
            $r.Block = $true
            $r.Reasons += ("descendant pid {0} [{1}] cannot be proven non-server (path='{2}', argv={3})" -f `
                $c.Pid, $(if ($name) { $name } else { 'UNREADABLE-NAME' }), $(if ($path) { $path } else { 'UNREADABLE' }), `
                $(if ($cmd) { 'present' } else { 'UNREADABLE' }))
        }
    }
    return $r
}

# Suspect scan for the WRAPPER-IDENTITY-LOST path: without a live wrapper there is no
# parentage to lean on, so a llama-named process is suspect unless it is READABLY foreign
# (visible path outside this root). Under-root, unreadable-path, or unreadable-argv all
# count as possible descendants of the dead boot -> cleanup must block. An under-root
# Q4Launch.exe helper is equally suspect: it may still hold a suspended/running child.
function Get-Q4SuspectLlama {
    param([array]$LlamaProcs)
    return @($LlamaProcs | Where-Object {
        (Test-Q4PathUnderRoot $_.ExePath) -or (-not $_.ExePath) -or (-not $_.CommandLine) })
}

# TRI-STATE attribution of llama-server processes (review: a two-way under-root/else split
# silently files an UNATTRIBUTABLE process - unreadable path or argv - under "foreign", so
# stop's no-state path claimed "not running" next to a possible server of this tree).
# Only a READABLE image path outside the root can prove a process is not ours: Test-
# Q4PathUnderRoot returns $false for an empty ExePath, which is absence of evidence, not
# evidence of foreignness; unreadable argv is how a hidden server hides (same principle as
# Get-Q4SuspectLlama / Get-Q4DescendantVerdict). Returns @{ Ours; Unattributable; Foreign }
# (arrays, mutually exclusive, covering $Procs). Callers must REFUSE on Unattributable and
# may only report Foreign for what is provably foreign. Never print CommandLine.
function Get-Q4LlamaAttribution {
    param([array]$Procs)
    $ours = @(); $unknown = @(); $foreign = @()
    foreach ($c in $Procs) {
        $path = "" + $c.ExePath
        $cmd = "" + $c.CommandLine
        if (Test-Q4PathUnderRoot $path) { $ours += $c }
        elseif (-not $path -or -not $cmd) { $unknown += $c }
        else { $foreign += $c }
    }
    return @{ Ours = $ours; Unattributable = $unknown; Foreign = $foreign }
}
function Get-Q4SuspectOwn {
    param($Inventory)
    # returns @{ Suspects=@(objects with Pid,Name,ExePath); Reason } - STRICT: an
    # unreadable inventory yields Reason and callers must block, never see "none".
    if (-not $Inventory.Ok) { return @{ Suspects = @(); Reason = $Inventory.Reason } }
    $s = @()
    foreach ($c in $Inventory.Procs) {
        if ($c.Name -ieq 'llama-server.exe') {
            if ((Test-Q4PathUnderRoot $c.ExePath) -or (-not $c.ExePath) -or (-not $c.CommandLine)) { $s += $c }
        }
        elseif ($c.Name -ieq 'Q4Launch.exe' -and (Test-Q4PathUnderRoot $c.ExePath)) { $s += $c }
        elseif ($c.Name -ieq 'powershell.exe' -and $c.CommandLine -match 'serve\.ps1' -and
                (($c.CommandLine.IndexOf($script:Q4Root, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                 ($script:Q4ScriptDir -and $c.CommandLine.IndexOf($script:Q4ScriptDir, [StringComparison]::OrdinalIgnoreCase) -ge 0))) { $s += $c }
    }
    return @{ Suspects = $s; Reason = '' }
}

# ---- zip entry safety (zip-slip + destination reparse, checked BEFORE extract) --
function Get-Q4ExtractHazards {
    param([string]$Zip, [string]$DestDir)
    $haz = @()
    if (-not ('System.IO.Compression.ZipFile' -as [type])) {
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
    }
    $names = @()
    try {
        $za = [System.IO.Compression.ZipFile]::OpenRead($Zip)
        try { $names = @($za.Entries | ForEach-Object { "" + $_.FullName }) } finally { $za.Dispose() }
    } catch { return @("cannot open archive for entry enumeration: " + $_.Exception.Message) }
    if (-not $names.Count) { $haz += 'archive contains no entries' }
    foreach ($n in $names) {
        if ($n -match '(^|[\\/])\.\.([\\/]|$)') { $haz += ("path-traversal entry: " + $n) }
        if ($n -match '^[A-Za-z]:' -or $n.StartsWith('/') -or $n.StartsWith('\')) { $haz += ("absolute-path entry: " + $n) }
        if ($n.Contains(':')) { $haz += ("colon (ADS/NTFS stream) entry: " + $n) }
        # Every extracted target - DLL leaves included - is checked against existing
        # reparse points along its chain and at the leaf itself.
        $flat = ($n -replace '/', '\').TrimEnd('\')
        if ($flat) {
            $target = Join-Path $DestDir $flat
            foreach ($b in @(Get-Q4ReparseOffenders -Paths @($target))) { $haz += ("reparse/unreadable at extract target for entry '" + $n + "': " + $b) }
        }
    }
    return $haz
}

# ---- log rotation (own copy, small) ----------------------------------------
function Invoke-Q4LogRotate {
    param([string]$Path, [int]$Keep = 0)
    if ($Keep -le 0) { $Keep = [int]$script:Q4Defaults.LogKeep }
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $oldest = "$Path.$Keep"
        if (Test-Path -LiteralPath $oldest) { Remove-Item -LiteralPath $oldest -Force -ErrorAction Stop }
        for ($i = $Keep - 1; $i -ge 1; $i--) {
            $src = "$Path.$i"; $dst = "$Path." + ($i + 1)
            if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop }
        }
        Move-Item -LiteralPath $Path -Destination "$Path.1" -Force -ErrorAction Stop
        return "$Path.1"
    } catch { return ('FAILED: ' + $_.Exception.Message) }
}
