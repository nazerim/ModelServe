<#
  serve.ps1  -  foreground llama-server on native Windows. Twin of ../serve.sh.

  Usage - via the policy-proof wrapper (this box is AllSigned at LocalMachine scope, so a bare
  ".\serve.ps1" is refused with "is not digitally signed"; cmd.exe is not subject to
  ExecutionPolicy and -ExecutionPolicy Bypass sets Process scope, which outranks LocalMachine):

      serve.cmd                                   # q5 (default), 262,144 ceiling, bound for LAN + WSL
      serve.cmd -P q4 -Tier medium
      serve.cmd -Tier large                       # 163,840 ctx: most VRAM headroom
      serve.cmd -DryRun                           # print the resolved command, launch nothing
      serve.cmd -Bind loopback                    # Windows-local only, no key required

  (The underlying .ps1 can still be called directly as long as Bypass is passed, which is what
  serve.cmd does, and what the WSL-side harness scripts do: from WSL, call
  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\ModelServe\win\...)

  -Bind defaults to 'all' (0.0.0.0), so LAN and WSL clients both reach it. 'wsl' = the vEthernet
  (WSL) adapter only; 'lan' = the LAN adapter's single IPv4 (refusing to guess when more than one
  adapter carries a default route); 'loopback' = this box only. Every non-loopback bind REQUIRES
  LLAMA_API_KEY (same policy as serve.sh - llama-server's CORS is '*' by default). Nothing here
  changes a firewall rule: the printed hint is for you to run, once, elevated.
  Everything is env-overridable too, so start.ps1 and a Task Scheduler entry can pass knobs
  without editing this file:  $env:Q / $env:CTX / $env:SPLIT / ...

  The ceilings and splits are WSL measurements; see config.ps1 and win/README.md.
#>
[CmdletBinding()]
param(
    # Default profile: q5 (Q5_K_M). q4 is the other one (Q4_K_XL). Use -Tier / -Ctx for a smaller window.
    [string]$Q      = $(if ($env:Q)      { $env:Q }      else { 'q5' }),
    # -P is the real name for what is being selected: a PROFILE (gguf + context + batch + ceiling
    # + alias). -Q stays a synonym so "Q=q4" keeps working from both sides of the bridge.
    [string]$P      = $(if ($env:P)      { $env:P }      else { '' }),
    [string]$Tier   = $(if ($env:TIER)  { $env:TIER }  else { 'max' }),
    [string]$Model    = $(if ($env:MODEL)   { $env:MODEL }   else { '' }),
    [string]$ModelDir = $(if ($env:MODEL_DIR) { $env:MODEL_DIR } else { '' }),
    [int]$Ctx     = $(if ($env:CTX)    { [int]$env:CTX }    else { 0 }),      # 0 = the tier's size
    [int]$Npred   = $(if ($env:NPRED)  { [int]$env:NPRED }  else { 32768 }),
    [string]$Split  = $(if ($env:SPLIT)  { $env:SPLIT }   else { '' }),       # '' = the profile default
    [string]$Ngl    = $(if ($env:NGL -or $env:NGL -eq '0') { $env:NGL } else { '99' }),
    # K cache type. Empty = the profile's (q8_0 without a profile).
    [string]$Kv     = $(if ($env:KV)     { $env:KV }      else { '' }),
    # V cache type (-ctv). Empty = the profile's, else same as -Kv. Mixed example: -Kv q8_0 -KvV q4_0.
    [string]$KvV    = $(if ($env:KVV)    { $env:KVV }     else { '' }),
    # Draft-context KV type (-ctkd/-ctvd). Empty = llama.cpp's own default, which is f16 EVEN WHEN
    # the target is q8_0 - so the MTP head's KV quietly costs ~4 KiB/token on the 3080. The profile sets it.
    [string]$KvDraft  = $(if ($env:KVDRAFT) { $env:KVDRAFT } else { '' }),
    # Per-tensor device pin (-ot). The right-hand side is a DEVICE buffer type on this build
    # (CPU / CUDA0 / CUDA1), which is what makes pinning one layer possible at all -
    # --spec-draft-device does nothing for an in-file MTP head.
    [string]$OvTensor = $(if ($env:OVTENSOR) { $env:OVTENSOR } else { '' }),
    # mmproj device. Empty = the profile's (cpu without a profile).
    [string]$Mm     = $(if ($env:MM)     { $env:MM }      else { '' }),
    # 0 = the profile's value (8192/256 for q5, 8192/512 for q4; 1024/256 without a profile).
    [int]$Batch   = $(if ($env:BATCH)  { [int]$env:BATCH }  else { 0 }),
    [int]$Ubatch  = $(if ($env:UBATCH) { [int]$env:UBATCH } else { 0 }),
    [string]$MinP = $(if ($env:MINP)   { $env:MINP }        else { '0' }),
    # MTP draft speculation. On this box the draft context is a SECOND allocation on top of the
    # 12 GiB of mapped weights, and native Windows has to fit it inside the host commit limit
    # with WSL's vmmem balloon still holding ~14 GB - so 'none' is a real lever, not just a knob
    # (it costs the ~1.9x decode speedup the WSL side measured). -Spec none drops both flags.
    [string]$Spec  = $(if ($env:SPEC)   { $env:SPEC }        else { 'draft-mtp' }),
    [int]$SpecMax = $(if ($env:SPECMAX) { [int]$env:SPECMAX } else { 2 }),
    [int]$Port    = $(if ($env:PORT)   { [int]$env:PORT }   else { 8000 }),
    # 0 = the profile's measured ceiling (clamped). Set it explicitly to probe ABOVE the ceiling:
    # without this knob a ladder run at 212,992 would be silently clamped to 196,608 and report a
    # PASS for a configuration that was never actually booted - the most dangerous kind of fake.
    [int]$Ceil    = $(if ($env:CEIL)   { [int]$env:CEIL }   else { 0 }),
    [string]$Bind   = $(if ($env:BIND)   { $env:BIND }      else { 'all' }),
    [string]$Alias  = $(if ($env:ALIAS)  { $env:ALIAS }     else { '' }),
    # -Bin swaps in a different llama-server.exe (e.g. the patched CUDA build that carries
    # --cache-dir). -CacheDir/-CacheMax steer the disk prompt cache; -NoCacheDir turns it off.
    # Empty defaults are resolved against config.ps1 AFTER it is dot-sourced, below.
    [string]$Bin      = $(if ($env:BIN) { $env:BIN } else { '' }),
    [string]$CacheDir = $(if ($env:CACHE_DIR) { $env:CACHE_DIR } else { '' }),
    [int]$CacheMax    = $(if ($env:CACHE_MAX) { [int]$env:CACHE_MAX } else { -1 }),
    # Checkpoint budget for the disk tier (0 = send nothing and accept llama.cpp's own defaults).
    [int]$Ctxcp       = $(if ($env:CTXCP) { [int]$env:CTXCP } else { -1 }),
    [int]$Cms         = $(if ($env:CMS)   { [int]$env:CMS }   else { -1 }),
    # RAM prompt cache (--cache-ram MiB). -1 = the profile's value (none without one); 0 turns it off.
    [int]$CacheRam    = $(if ($env:CACHE_RAM) { [int]$env:CACHE_RAM } else { -1 }),
    [ValidateSet('prebuilt','28092','32303')][string]$Track = $(if ($env:TRACK) { $env:TRACK } else { '32303' }),
    [switch]$NoCacheDir,
    [switch]$NoVerify,
    # Image/mtmd limits (llama.cpp -- --image-min-tokens, --image-max-tokens, --mtmd-batch-max-tokens).
    # 0 = the profile's value (1024/1024/1024 without a profile).
    [int]$ImageMinTokens = 0,
    [int]$ImageMaxTokens = 0,
    [int]$MtmdBatchMaxTokens = 0,
    # 32303 log file. start.ps1 names it so it can watch it; empty = serve.ps1 picks one.
    [string]$ServerLog = '',
    [switch]$DryRun,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$ExtraArgs
)

. (Join-Path $PSScriptRoot 'config.ps1')

# Defaults that come from config.ps1 must be applied AFTER dot-sourcing it: a param default is
# evaluated before the body runs, so $script:MSModels is still $null there (this bit me once).
if (-not $ModelDir) { $ModelDir = $script:MSModels }

# Which binary we are about to exec, and what the cache was asked to do. $Exe rather than
# $script:MSExe everywhere below: the cache probe, the assertions, the printed command and the
# exec must all describe the SAME binary, or the summary lies about the boot.
# Track selects the binary: prebuilt (b11034, no disk), 28092 (patched --cache-dir), 32303 (upstream PR 32303 --cache-disk).
$Exe = Resolve-MSExe -Bin $Bin -Track $Track   # same resolver start.ps1 uses (config.ps1)
$ExeParent = Split-Path -Parent $Exe                                  # bare 'llama-server.exe' has no parent
$ExeTag    = $(if ($ExeParent) { (Split-Path -Leaf $ExeParent) -replace '_', '' } else { 'cwd' })
if (-not $CacheDir -and -not $NoCacheDir) { $CacheDir = $script:MSCacheDir }
$CacheDirWasDefault = [bool]($CacheDir -and (-not $PSBoundParameters.ContainsKey('CacheDir')) -and (-not $env:CACHE_DIR))
# -1 means "caller said nothing", because 0 is a real value: llama.cpp treats --cache-dir-max 0 as
# "disable the cache", and rewriting 0 to the default both ignores the caller and (worse) still
# counts as an explicit request. Same sentinel pattern as -Ctxcp/-Cms below.
if ($CacheMax -lt 0) { $CacheMax = $script:MSCacheMaxMiB }
if ($CacheMax -eq 0) {
    [Console]::Error.WriteLine('note: -CacheMax 0 means "no disk tier"; booting without --cache-dir.')
    $NoCacheDir = $true; $CacheDir = ''
}
# -NoCacheDir wins over -CacheDir and CACHE_DIR: no cache flags are sent below.
if ($NoCacheDir) { $CacheDir = '' }
# -1 means "caller said nothing": take config's budget. 0 stays an explicit "omit the flag".
if ($Ctxcp -eq -1) { $Ctxcp = $script:MSCtxcp }
if ($Cms   -eq -1) { $Cms   = $script:MSCms }
# An explicitly requested cache must never be dropped quietly; a defaulted one may fall back
# with a warning, so the pinned prebuilt b11034 keeps booting exactly as it always did.
$CacheAsked = [bool]($PSBoundParameters.ContainsKey('CacheDir') -or $PSBoundParameters.ContainsKey('CacheMax') -or $env:CACHE_DIR -or $env:CACHE_MAX)

# Capture the requested override BEFORE the profile lookup overwrites $Ceil - the param is also
# named -Ceil, so reading it after the table lookup would always yield the profile default.
$CeilReq = $Ceil

# ---- resolve profile + tier ---------------------------------------------
# -P names a profile (q5|q4). -Q is a synonym, so the WSL habit of "Q=q4 TIER=medium"
# keeps working on both sides; when both are given, -P wins.
if ($P) { $Q = $P }
if (-not $script:MSProfiles.Contains($Q) -and -not $Model) {
    Write-Host ("-P/-Q must be one of: " + (($script:MSProfiles.Keys) -join '|') + " (or pass -Model <path>)") -ForegroundColor Red; exit 2
}
if (-not $script:MSTiers.Contains($Tier)) {
    Write-Host ("Tier must be one of: " + (($script:MSTiers.Keys) -join '|')) -ForegroundColor Red; exit 2
}

if ($Model) {
    # Explicit path wins and is trusted: no clamp unless an override was explicitly requested.
    $Ceil = $CeilReq; $prof = $null
    $ModelPath = $Model
    if (-not $Alias) { $Alias = 'qwen3.8-27b' }
    if (-not $Split) { $Split = '47,19' }   # the split this path has always booted with
} else {
    $prof  = $script:MSProfiles[$Q]
    $ModelPath = Join-Path $ModelDir $prof.File
    $Ceil  = [int]$prof.Ceil
    if ($CeilReq) { $Ceil = $CeilReq }                  # unless the caller was explicit
    if (-not $Alias) { $Alias = $prof.Alias }
    if (-not $Split) { $Split = $prof.Split }
    # Profile values fill in only what the caller left unset (param or env). Unset = empty, 0 or -1.
    # Batch and ubatch are independent: a profile batch that is not measured with a caller ubatch is
    # the caller's call, and the check below refuses an invalid pair.
    if (-not $Kv)     { $Kv     = $prof.Kv }
    # Caller sets only -Kv: V follows K, as before. The profile's V is used when K is the profile's K.
    if (-not $KvV)    { $KvV    = if ($Kv -eq $prof.Kv) { $prof.KvV } else { $Kv } }
    if (-not $Mm)     { $Mm     = $prof.Mm }
    if (-not $Batch)  { $Batch  = [int]$prof.Batch }
    if (-not $Ubatch) { $Ubatch = [int]$prof.Ubatch }
    if (-not $ImageMinTokens)     { $ImageMinTokens     = [int]$prof.ImageMin }
    if (-not $ImageMaxTokens)     { $ImageMaxTokens     = [int]$prof.ImageMax }
    if (-not $MtmdBatchMaxTokens) { $MtmdBatchMaxTokens = [int]$prof.MtmdBatch }
    if ($CacheRam -lt 0) { $CacheRam = [int]$prof.CacheRam }
    # Same rule as the batch: the profile's pin and draft-KV apply unless the caller asked for
    # something else, so an A/B can override either one without editing config.ps1.
    if ($prof.OvTensor -and -not $PSBoundParameters.ContainsKey('OvTensor') -and -not $env:OVTENSOR) { $OvTensor = $prof.OvTensor }
    if ($prof.KvDraft  -and -not $PSBoundParameters.ContainsKey('KvDraft')  -and -not $env:KVDRAFT)  { $KvDraft  = $prof.KvDraft }
}
# Defaults for what no profile supplied (-Model, or a blank field): the values these knobs always had.
if (-not $Kv)     { $Kv = 'q8_0' }
if (-not $KvV)    { $KvV = $Kv }
if (-not $Mm)     { $Mm = 'cpu' }
if (-not $Batch)  { $Batch = 1024 }
if (-not $Ubatch) { $Ubatch = 256 }
if (-not $ImageMinTokens)     { $ImageMinTokens = 1024 }
if (-not $ImageMaxTokens)     { $ImageMaxTokens = 1024 }
if (-not $MtmdBatchMaxTokens) { $MtmdBatchMaxTokens = 1024 }
# `none` is the documented way to ask for NO pin / NO draft-KV override on a profile that ships
# with them. An empty string would be the obvious spelling but it does not survive
# `powershell -File` from WSL (the argument can vanish entirely, silently reverting to the
# profile), and "the flag I tested with is not the flag I documented" is the bug class here.
if ($OvTensor -eq 'none') { $OvTensor = '' }
if ($KvDraft  -eq 'none') { $KvDraft  = '' }

# Tier picks a size WITHIN a profile; max = that profile's measured ceiling. A smaller tier keeps the
# profile's batch, KV and pins rather than carrying a second set of numbers nobody has measured.
$CtxWant = $Ctx
if (-not $CtxWant) {
    $tierCtx = [int]$script:MSTiers[$Tier]
    $CtxWant = if ($tierCtx) { $tierCtx } elseif ($Ceil) { $Ceil } else { 131072 }
}
if ($CeilReq -and $prof -and ($Ceil -ne [int]$prof.Ceil)) {
    # stderr, like serve.sh's clamp note: win_run captures both streams into one file, so an
    # informational line must never be something a parser can mistake for the record.
    [Console]::Error.WriteLine(('NOTE: ceiling overridden to {0} (profile default {1}) - this size is UNMEASURED ground.' -f $Ceil, $prof.Ceil))
}
if ($Ceil -and $CtxWant -gt $Ceil) {
    [Console]::Error.WriteLine("note: CTX=$CtxWant exceeds the ceiling in force ($Ceil) for $Q; clamping.")
    # The CLAMPED value is the truth about what will exec, and the summary line below is the single
    # record the harness parses - so the record must carry 196608, not the 221184 that was asked for.
    $CtxWant = $Ceil
}

# ---- guards ---------------------------------------------------------------
if (-not (Test-Path $Exe)) {
    Write-Host "missing $Exe - run install-windows.cmd first (or fix -Bin)" -ForegroundColor Red; exit 1
}
if (-not (Test-Path $ModelPath)) {
    Write-Host "no such model: $ModelPath" -ForegroundColor Red
    Write-Host "  models live on NTFS for the native server; copy them with:" -ForegroundColor Red
    Write-Host "      install-windows.cmd -Models q5,mmproj" -ForegroundColor Red
    exit 1
}
$Mmproj = Join-Path $ModelDir 'mmproj-F16.gguf'
if (-not (Test-Path $Mmproj)) { Write-Host "no such mmproj: $Mmproj" -ForegroundColor Red; exit 1 }

# Bind resolution: the ONE shared resolver in config.ps1 (wsl / lan / all / loopback / literal),
# so the key gate below, start.ps1's poll, the advertised faces and the firewall hint cannot
# drift apart. start.ps1 normally hands us the RESOLVED literal already, but a direct
# `serve.cmd -Bind lan` must resolve identically - which is why this lives in config.ps1.
$bindRes = Resolve-MSBind -Bind $Bind -Port $Port
if (-not $bindRes) { exit 1 }
$BindHost = $bindRes.BindHost

# API key: from the environment only, never argv. Any non-loopback bind REQUIRES it -
# llama-server also defaults CORS to '*', so an open unauthenticated endpoint is exactly
# what serve.sh refuses, and the same rule applies here.
$key = Resolve-MSApiKey
if ($BindHost -ne '127.0.0.1' -and -not $key) {
    Write-Host "refusing to bind $BindHost with no API key." -ForegroundColor Red
    Write-Host "  set it persistently (a terminal-only export dies with the shell and never" -ForegroundColor Red
    Write-Host "  reaches a scheduled launch), then re-run:" -ForegroundColor Red
    Write-Host "      setx LLAMA_API_KEY <the-key>" -ForegroundColor Red
    Write-Host "  or keep it local:  -Bind loopback" -ForegroundColor Red
    exit 2
}
if ($key) { $env:LLAMA_API_KEY = $key.Value }   # the child inherits; argv stays clean

# llama.cpp commit), so entries from another profile - or another size/batch/KV within one profile -
# are not merely unusable: the startup sweep classifies them as foreign and DELETES them. Seen live:
# The directory name carries every part of the identity that survives a boot: model (profile name, or
# file stem with -Model), resolved ctx, split, batch/ubatch, KV types and a hash of -OvTensor. Characters outside
# [A-Za-z0-9.-] are dropped (underscores too), since the harness field parser only accepts [A-Za-z0-9.,/-].
# Reject drive-relative paths (C:cache32303), a sign of WSL mangling. Test the raw value: GetFullPath hides it.
if (-not $NoCacheDir -and $CacheDir -match '^[A-Za-z]:(?![\\/])') {
    Write-Host ("refusing: -CacheDir '$CacheDir' has no slash after the drive letter (WSL mangling?). Use C:/... form.") -ForegroundColor Red
    exit 2
}
$CacheId = ''
if ($CacheDir -and $CacheDirWasDefault) {
    $ModelTag = if ($Model) { [System.IO.Path]::GetFileNameWithoutExtension($Model) } else { $Q }
    $KvId     = ($Kv -replace '_', '')
    if ($KvV -ne $Kv) { $KvId += 'v' + ($KvV -replace '_', '') }
    $SplitId  = $Split -replace '[^A-Za-z0-9.]', 'x'
    # -OvTensor pin: 8 hex digits of its SHA-256, so layouts that differ only by -ot get separate dirs.
    $PinId    = ''
    if ($OvTensor) {
        $pinHex = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($OvTensor))) -replace '-', ''
        $PinId  = '-pin' + $pinHex.Substring(0, 8).ToLower()
    }
    $CacheId  = '{0}-{1}-s{2}-{3}x{4}-{5}{6}' -f ($ModelTag -replace '[^A-Za-z0-9.-]', ''), $CtxWant, $SplitId, $Batch, $Ubatch, $KvId, $PinId
    $CacheDir = Join-Path $script:MSCacheDir $CacheId
} elseif ($CacheDir) {
    $CacheId = (Split-Path -Leaf $CacheDir) -replace '_', ''
    try   { $CacheDir = [System.IO.Path]::GetFullPath($CacheDir) }   # relative paths differ between
    catch { }                                                        # serve.cmd (cwd C:\) and start.ps1
}
if ($CacheId) { $CacheId = $CacheId -replace '_', '' }
# Forward slashes survive WSL/bash unquoted
if ($CacheDir) { $CacheDir = $CacheDir -replace '\\', '/' }

# Probed, never assumed. Cache flags differ by track: 28092 uses --cache-dir/--cache-dir-max; 32303 uses --cache-disk/--cache-disk-max-size.
$CacheTag = 'off'
if (-not $NoCacheDir -and $CacheDir) {
    $cacheFlag  = if ($Track -eq '32303') { '--cache-disk' } else { '--cache-dir' }
    $cacheMaxFlag = if ($Track -eq '32303') { '--cache-disk-max-size' } else { '--cache-dir-max' }
    if ((Test-MSFlagSupport -Exe $Exe -Flag $cacheFlag) -ne 'supported') {
        if ($CacheAsked) {
            Write-Host ("refusing: this llama-server has no $cacheFlag.") -ForegroundColor Red
            Write-Host "  binary: $Exe" -ForegroundColor Red
            if ($Track -eq '32303') {
                Write-Host "  --cache-disk needs a build of master + PR 32303 (see win/README.md)." -ForegroundColor Red
            } else {
                Write-Host "  --cache-dir needs a build of master + PR 28092 (see win/README.md, Disk KV cache)." -ForegroundColor Red
            }
            Write-Host "  either point -Bin at such a build, or say -NoCacheDir to boot RAM-only." -ForegroundColor Red
            exit 2
        }
        [Console]::Error.WriteLine("note: $Exe has no $cacheFlag - prompt cache stays RAM-only.")
        $CacheDir = ''
        $CacheTag = 'unsupported'
    } else {
        if ((-not (Test-Path $CacheDir)) -and (-not $DryRun)) { New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null }
        # The tag goes on the record line, and prof_field() in win/wsl-harness.sh only accepts
        # [A-Za-z0-9.,/-] - a Windows path with backslashes parses as "C", a plausible WRONG value
        # instead of nothing. So the record carries the identity leaf, not the full path.
        $cacheMaxLabel = if ($Track -eq '32303') { 'diskMiB' } else { 'MiB' }
        $CacheTag = '{0}/{1}{2}' -f $CacheId, $CacheMax, $cacheMaxLabel
        if (-not $DryRun) {
            # One instance per cache dir: entries are opened with an exclusive handle, and an
            # instance that cannot read a sibling's metadata deletes it in its startup sweep.
            $others = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID })
            if ($others.Count) {
                [Console]::Error.WriteLine(("warning: {0} llama-server process(es) already running while the disk cache is on." -f $others.Count))
                [Console]::Error.WriteLine(("         give each instance its own -CacheDir or they will erase each other's entries in {0}" -f $CacheDir))
            }
            # Free space is information, never a reason to kill a boot: DriveInfo throws on a UNC or
            # otherwise odd path and $ErrorActionPreference is Stop, which would abort the launch with
            # a .NET message instead of the server's own output.
            try {
                $drv = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($CacheDir))
                $freeGB = [math]::Round($drv.AvailableFreeSpace / 1GB, 1)
                if ($freeGB -lt (($CacheMax / 1024) + 20)) {
                    [Console]::Error.WriteLine(("note: {0} GB free for a {1} MiB cache cap; an entry costs ~448 MiB + ~46 KiB/token." -f $freeGB, $CacheMax))
                }
            } catch {
                [Console]::Error.WriteLine(("note: could not check free space for {0} ({1})" -f $CacheDir, $_.Exception.Message))
            }
        }
    }
}

# llama.cpp requires n_ubatch <= n_batch and n_batch a multiple of n_ubatch, and it aborts partway
# through loading when they disagree. Refuse up front instead: a boot that dies after 12 GiB of
# weight upload looks like a memory problem, and the whole point here is not to misread those.
if (([int]$Ubatch -lt 1) -or ([int]$Ubatch -gt [int]$Batch) -or (([int]$Batch % [int]$Ubatch) -ne 0)) {
    Write-Host ("-Batch/-Ubatch invalid: {0}/{1} - llama.cpp requires ubatch <= batch and batch % ubatch == 0" -f $Batch, $Ubatch) -ForegroundColor Red
    exit 2
}

# ---- assemble args --------------------------------------------------------
$A = @(
    '-m', $ModelPath
    '--mmproj', $Mmproj
    '--jinja'
    '--image-min-tokens', "$ImageMinTokens", '--image-max-tokens', "$ImageMaxTokens", '--mtmd-batch-max-tokens', "$MtmdBatchMaxTokens"
    '-sm', 'layer'
    '-c', "$CtxWant", '-np', '1'
    '-n', "$Npred"
    '-b', "$Batch", '-ub', "$Ubatch"
    '--host', $BindHost, '--port', "$Port"
    '--alias', $Alias
)
# Conditional, like serve.sh: a blank element in the array would hand llama-server an empty
# argument, and a stray trailing space once silently truncated a command.
if ($Split) { $A += @('--tensor-split', $Split) }
if ($Spec -and $Spec -ne 'none') { $A += @('--spec-type', $Spec, '--spec-draft-n-max', "$SpecMax") }
if ($Ngl)   { $A += @('-ngl', $Ngl) }
if ($Kv)    { $A += @('-ctk', $Kv, '-ctv', $KvV) }
if ($KvDraft)  { $A += @('-ctkd', $KvDraft, '-ctvd', $KvDraft) }
if ($OvTensor) { $A += @('-ot', $OvTensor) }
$A += @('--min-p', $MinP)
# Only when the disk tier is actually on. b11034 accepts -ctxcp/-cms happily, so sending them on a
# prebuilt boot would silently change its RAM-cache behaviour away from the numbers recorded for it
# - and the whole point of the probe's fallback path is "boot unchanged".
if ($CacheDir) {
    if ($Ctxcp -gt 0) { $A += @('-ctxcp', "$Ctxcp") }
    if ($Cms   -gt 0) { $A += @('-cms',   "$Cms") }
}
switch ($Mm) {
    'cpu'   { $A += @('--no-mmproj-offload') }
    '3080'  { $A += @('-mmdev', 'CUDA1') }
    'cuda0' { $A += @('-mmdev', 'CUDA0') }
    default { Write-Host "Mm must be cpu|3080|cuda0" -ForegroundColor Red; exit 2 }
}
# Cache flags go in only when the probe kept $CacheDir alive (see above).
if ($CacheDir) {
    if ($Track -eq '32303') {
        $A += @('--cache-disk', $CacheDir, '--cache-disk-max-size', "$CacheMax")
    } else {
        $A += @('--cache-dir', $CacheDir, '--cache-dir-max', "$CacheMax")
    }
}
# RAM prompt cache. Not sent when the passthrough already carries --cache-ram (w8 does): never twice.
if ($CacheRam -ge 0 -and -not (@($ExtraArgs) -match '^--cache-ram(=|$)')) { $A += @('--cache-ram', "$CacheRam") }
# 32303 runs in its own console, so its output goes to --log-file. start.ps1 passes -ServerLog to watch it.
if ($Track -eq '32303') {
    $logFile = if ($ServerLog) { $ServerLog } else { Join-Path $script:MSLogs "server32303-$(Get-Date -Format yyyyMMdd-HHmmss).log" }
    $A += @('--log-file', $logFile)
}

# ASSERT the command that will ACTUALLY EXEC - $A plus the passthrough tail. Asserting on $A alone
# left a hole: `serve.cmd --api-key <secret>` arrives through ValueFromRemainingArguments, lands in
# argv, and every assertion still passes while the summary prints AUTH=yes.
$Final = @($A) + @($ExtraArgs)
$flat = $Final -join ' '
foreach ($tok in $Final) {
    if ($tok -eq '--api-key' -or $tok -like '--api-key=*') {
        Write-Host 'refusing: the API key must not be in argv (any process that can enumerate' -ForegroundColor Red
        Write-Host 'command lines here could read it). Set LLAMA_API_KEY instead - serve.ps1' -ForegroundColor Red
        Write-Host 'resolves it from Process/User/Machine scope on its own.' -ForegroundColor Red
        exit 2
    }
}
# Auth must be active without the secret appearing in the assembled argv. On the WSL side a summary
# that read "AUTH=yes" once hid the fact that --api-key was never appended. Same trap here.
if ($Final -contains '--api-key') { Write-Host "internal error: -api-key must never be in argv" -ForegroundColor Red; exit 3 }
if ($key -and $env:LLAMA_API_KEY -ne $key.Value) { Write-Host "internal error: key resolved but not exported" -ForegroundColor Red; exit 3 }
if ($Final -notcontains $Alias) { Write-Host "internal error: --alias value missing from argv" -ForegroundColor Red; exit 3 }
# Requested != delivered. Tonight's lesson: -devd reached argv, was parsed, was printed back, and
# still did nothing - so assert what we can see, and let the log confirm what it actually did.
if ($OvTensor -and ($Final -notcontains '-ot'))   { Write-Host 'internal error: pin requested but -ot absent from argv' -ForegroundColor Red; exit 3 }
if ($KvDraft  -and ($Final -notcontains '-ctkd')) { Write-Host 'internal error: draft KV type requested but -ctkd absent from argv' -ForegroundColor Red; exit 3 }
$req = @('--tensor-split', '-ctk')
if ($Spec -and $Spec -ne 'none') { $req = @("--spec-type $Spec") + $req }
if ($CacheDir) {
    if ($Track -eq '32303') { $req += @('--cache-disk', '--cache-disk-max-size') }
    else { $req += @('--cache-dir', '--cache-dir-max') }
}
if ($CacheDir -and $Ctxcp -gt 0) { $req += '-ctxcp' }
if ($CacheDir -and $Cms   -gt 0) { $req += '-cms' }
foreach ($r in $req) {
    if ($flat -notlike "*$r*") { Write-Host "internal error: '$r' missing from argv" -ForegroundColor Red; exit 3 }
}

# Device-order guard. --tensor-split is positional in CUDA order, and on this box CUDA0 is the
# 5070 Ti - the *opposite* of nvidia-smi's index order. If an update ever inverts it, the split
# numbers silently mean the wrong cards, so check the live enumeration instead of assuming.
if (-not $NoVerify -and -not $DryRun) {
    $devs = (Get-MSNative -Exe $Exe -Arguments @('--list-devices')) -join "`n"
    if ($devs -notmatch "CUDA0:.*$([regex]::Escape($script:MSCuda0MustContain))") {
        Write-Host "REFUSING: CUDA0 is not the $script:MSCuda0MustContain, so -Split $Split favours the wrong card." -ForegroundColor Red
        Write-Host ($devs -replace '(?s)^.*Available devices', 'Available devices')
        Write-Host "  pass -NoVerify to override (and then re-derive the split), or fix -Split." -ForegroundColor Red
        exit 4
    }
    Write-Host ("devices ok: " + (($devs | Select-String 'CUDA\d' | ForEach-Object { $_.ToString().Trim() }) -join ' | ')) -ForegroundColor DarkGray
}

# Profile first, since that is the noun now (Tier is only the size knob within it).
$summary = 'P={0} Tier={1} Track={2} -> CTX={3} NPRED={4} SPLIT={5} NGL={6} KV={7} MM={8} BATCH={9}/{10} MINP={11} SPEC={14} ALIAS={12} BIND={13} AUTH={15} CKPT={16} CACHE={17} BIN={18} PIN={19} KVD={20}' -f `
    $Q, $Tier, $Track, $CtxWant, $Npred, $Split, $Ngl, $Kv, $Mm, $Batch, $Ubatch, $MinP, $Alias, $BindHost, $Spec, $(if ($key) { 'yes' } else { 'no' }), ('{0}/{1}' -f $Ctxcp, $Cms), $CacheTag, $ExeTag, $(if ($OvTensor) { $OvTensor -replace '[^A-Za-z0-9.,/-]','' } else { 'none' }), $(if ($KvDraft) { $KvDraft } else { 'f16' })
# Mixed KV only, so the unchanged KV record stays byte-identical. Same charset as PIN above.
if ($KvV -ne $Kv) { $summary += ' KVV=' + ($KvV -replace '[^A-Za-z0-9.,/-]', '') }

if ($DryRun) {
    Write-Host $summary
    foreach ($f in $bindRes.Faces) { Write-Host ("url: {0}" -f $f) }
    if ($bindRes.Hint) { Write-Host ("firewall: " + $bindRes.Hint) }
    Write-Host (' ' + $Exe + ' ' + $flat)
    exit 0
}

Write-Host $summary
foreach ($f in $bindRes.Faces) { Write-Host ("url: {0}" -f $f) }
if ($bindRes.Hint) {
    Write-Host 'firewall: LAN clients still need the inbound rule (elevated, once):' -ForegroundColor DarkGray
    Write-Host ("  " + $bindRes.Hint) -ForegroundColor DarkGray
}
# exec-equivalent: this script's exit code becomes llama-server's. $Final, so the asserted command
# and the exec'd command are the same string and cannot disagree.
# For 32303 track, launch via Launcher.exe to get CREATE_NEW_CONSOLE | CREATE_NEW_PROCESS_GROUP
if ($Track -eq '32303') {
    $launcher = Join-Path $PSScriptRoot 'Launcher.exe'
    if (-not (Test-Path $launcher)) { Write-Host "Launcher.exe not found" -ForegroundColor Red; exit 1 }
    $launchArgs = @('launch', $Exe) + $Final
    & $launcher @launchArgs
    # Launcher.exe prints the server PID, waits for the server and returns its exit code, so
    # $LASTEXITCODE below is the server's. start.ps1 sees this process end when the server is gone.
}
else {
    & $Exe @Final
}
exit $LASTEXITCODE
