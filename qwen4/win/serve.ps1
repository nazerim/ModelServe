<#
  qwen4/win/serve.ps1  -  foreground llama-server for the ISOLATED Qwen4 deployment.
  Run it through serve.cmd (this box is AllSigned at LocalMachine scope).

      serve.cmd -DryRun                 # print record + resolved command, run nothing
      serve.cmd                         # real boot: 127.0.0.1:8001, ctx 32768, 1 slot

  Hard boundaries (review-enforced):
    * NO arbitrary passthrough: -ExtraArgs does not exist. Unknown switches die in the
      parameter binder; every accepted value passes an allowlist (config.ps1), so an
      argument can never smuggle a flag, a secret, or a newline into llama-server's argv.
    * NO -ModelDir / -Bin / root overrides: model dir and binary are the fixed canonical
      paths under C:\ModelServe\qwen4. Verified shards can only be the manifest files in
      the verified location - the gate verifies exactly the path it will exec.
    * loopback bind by default; exposing further needs QWEN4_API_KEY and is a deliberate
      decision (README). LLAMA_API_KEY (the PRODUCTION variable) is stripped from the child
      environment unless this tree's own key supplies it. The key never reaches argv.
    * no disk prompt cache flags on the pinned b12973 track; MTP off by default
      (--spec-type none; -SpecType draft-mtp opts in and FORCES the disk cache off -
      restore-with-MTP is untested);
      lazy mmap (--load-mode mmap); -np 1. Each is asserted against the FINAL argv before
      exec. QWEN4_BIN=qdc opts into the fork build's --cache-disk tier (ON by default,
      per-configuration dir under <root>\cache; -NoCacheDisk disables it) - README.md.
    * telemetry fails closed: any GGML_KQNET_PUBLIC_TOKEN in the env scopes aborts the boot;
      the child always gets GGML_NO_TELEMETRY=1.

  Gates needing a live OS (running servers, port, GPU headroom) are start.ps1's job;
  binary gates (exists, track pin: b12973 build / qdc commit, required flags) run on real boots.
#>
[CmdletBinding()]
param(
    # All env fallbacks are QWEN4_*-prefixed on purpose: generic names exported for the
    # production server must never move this deployment's defaults.
    [int]$Ctx     = $(if ($env:QWEN4_CTX)  { [int]$env:QWEN4_CTX }  else { 0 }),   # 0 = config default
    [int]$Port    = $(if ($env:QWEN4_PORT) { [int]$env:QWEN4_PORT } else { 0 }),   # 0 = config default (8001)
    [string]$Bind = $(if ($env:QWEN4_BIND) { $env:QWEN4_BIND } else { 'loopback' }),
    [string]$Ngl       = $(if ($env:QWEN4_NGL) { $env:QWEN4_NGL } else { '' }),
    [string]$Split     = $(if ($env:QWEN4_SPLIT) { $env:QWEN4_SPLIT } else { '' }),
    [string]$OvTensor  = $(if ($env:QWEN4_OVTENSOR) { $env:QWEN4_OVTENSOR } else { '' }),
    [string]$Alias     = '',
    # NOTE: no -Npred / slot knob: this deployment is 1 slot (-np 1), always.
    # NOTE: no -ModelDir / -Bin: paths are fixed to the canonical root (review finding).
    [int]$Batch        = 0,        # 0 = build default (do not over-declare unmeasured values)
    [int]$Ubatch       = 0,
    [string]$Kv        = '',       # '' = build default (f16); q8_0 is a LATER tuning step
    [string]$KvV       = '',
    [int]$CacheRam     = -1,       # -1 = config default; 0 = send explicit disable; N = MiB
    # MTP (flag names verified in qwen4-build src/common/arg.cpp: --spec-type draft-mtp,
    # --spec-draft-n-max N, -bs/--backend-sampling). none = today's exact argv. draft-mtp
    # sends --spec-type draft-mtp + --spec-draft-n-max $SpecNMax (no other draft passthrough
    # exists - the forbidden-flag assertion below keeps it that way) and forces the disk
    # prompt cache OFF (its restore path is untested with a draft). -BackendSampling adds
    # -bs (independent of the spec type).
    [ValidateSet('none','draft-mtp')][string]$SpecType = 'none',
    [ValidateRange(1,8)][int]$SpecNMax = 2,       # used only when -SpecType draft-mtp
    [switch]$BackendSampling,
    # qdc track only: skip the fork's disk prompt cache (--cache-disk flags). Inert on b12973,
    # which never sends cache-disk flags at all.
    [switch]$NoCacheDisk,
    [switch]$NoVerify,             # skip build/flag probes (documented escape, never default)
    [switch]$DryRun,
    # Launch ownership nonce. A REAL boot only proceeds when start.ps1 wrote this exact
    # token into server.state AND its recorded wrapper PID is an ancestor of this process.
    # Direct serve.cmd real boots have neither - they are refused, by design (no bypass).
    [string]$RunToken = ''
)

. (Join-Path $PSScriptRoot 'config.ps1')
Initialize-Q4Deployment                    # fail-closed guards live in function scope (see config.ps1)
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
# Junction guard over EVERY managed path - directories AND files (shards, stamp, state,
# pid, exe, helper, cached archives), plus log rotation targets: a leaf file replaced by
# a symlink must not be read or hashed as if it were ours.
Assert-Q4TreeSafe -WithLogs

if (-not $Port)   { $Port = $script:Q4Port }
if (-not $Ctx)    { $Ctx = [int]$script:Q4Defaults.Ctx }
if (-not $Ngl)    { $Ngl = $script:Q4Defaults.Ngl }
if ($CacheRam -lt 0) { $CacheRam = [int]$script:Q4Defaults.CacheRam }
if (-not $Alias)  { $Alias = $script:Q4Alias }
if (-not $KvV)    { $KvV = $Kv }
$Exe = $script:Q4Exe                      # per QWEN4_BIN track (default: the canonical b12973 path)
# Disk prompt cache: qdc track only, ON by default (-NoCacheDisk opts out). b12973 sends none.
$CacheDisk = ($script:Q4BinKind -eq 'qdc') -and (-not $NoCacheDisk)
if ($SpecType -ne 'none' -and $CacheDisk) {
    # restoring a disk cache alongside an MTP draft is UNTESTED (mtp-test.ps1 ran without
    # the fork's disk tier) - so a draft boot never sends the --cache-disk flags.
    $CacheDisk = $false
    Write-Host 'note: disk prompt cache FORCED OFF for -SpecType draft-mtp (cache restore with an' -ForegroundColor Yellow
    Write-Host '  MTP draft is untested). Boot with -SpecType none to use it (README, "Initial parameters").' -ForegroundColor Yellow
}

# ---- value allowlists: refuse before anything else -------------------------
$bad = @()
foreach ($pair in @(@('Ctx',$Ctx), @('Port',$Port), @('Ngl',$Ngl), @('Split',$Split),
                    @('OvTensor',$OvTensor), @('Alias',$Alias), @('Batch',$Batch),
                    @('Ubatch',$Ubatch), @('Kv',$Kv), @('KvV',$KvV), @('CacheRam',$CacheRam),
                    @('SpecType',$SpecType), @('SpecNMax',$SpecNMax))) {
    $why = Get-Q4ValueRefusal -Name $pair[0] -Value $pair[1]
    if ($why) { $bad += $why }
}
if ($bad.Count) {
    Write-Host 'refusing: argument values outside the allowlist (nothing was launched or read):' -ForegroundColor Red
    $bad | ForEach-Object { Write-Host ("  " + $_) -ForegroundColor Red }
    exit 2
}
if ($Batch -and $Ubatch -and (($Ubatch -gt $Batch) -or (($Batch % $Ubatch) -ne 0))) {
    Write-Host ("refusing: -Batch/-Ubatch pair {0}/{1} invalid (llama.cpp: ubatch <= batch, batch %% ubatch == 0)" -f $Batch, $Ubatch) -ForegroundColor Red
    exit 2
}
if ($CacheDisk -and $CacheRam -eq 0) {
    Write-Host 'refusing: the qdc disk prompt cache requires a non-zero RAM cache (fork: --cache-disk needs' -ForegroundColor Red
    Write-Host '  --cache-ram != 0). Boot with -CacheRam <MiB>, or -NoCacheDisk for RAM-only.' -ForegroundColor Red
    exit 2
}

# ---- config-level gates (run even for -DryRun; they are decisions, not probes) ----

# 1. telemetry, fail closed.
$tele = @(Get-Q4TelemetryOffenders)
if ($tele.Count) {
    Write-Host 'refusing: telemetry opt-in token present - this deployment boots only with' -ForegroundColor Red
    Write-Host 'telemetry provably off. Remove the variable, then retry:' -ForegroundColor Red
    foreach ($t in $tele) { Write-Host ("  " + $t) -ForegroundColor Red }   # names only, never values
    Write-Host "  (values are never printed; rotate the token if it was ever shared)" -ForegroundColor Yellow
    exit 2
}

# 2. bind policy (shared resolver: same answers in start.ps1 and here).
$res = Resolve-Q4Bind -Bind $Bind
if ($res.BindHost) { $BindHost = $res.BindHost; $Loopback = $res.Loopback }
else {
    if ($res.Keyword) {
        Write-Host ("refusing: -Bind '{0}' is out of scope for the isolated qwen4 deployment." -f $Bind) -ForegroundColor Red
        Write-Host '  this server is localhost:8001 by design (README.md, "Isolation contract").' -ForegroundColor Red
        Write-Host '  to expose it deliberately, boot with a literal IPv4 AND set QWEN4_API_KEY' -ForegroundColor Red
        Write-Host '  (never LLAMA_API_KEY - that is the production variable) and open the firewall' -ForegroundColor Red
        Write-Host '  yourself; nothing in qwen4/win creates firewall rules.' -ForegroundColor Red
    } else {
        Write-Host ("refusing: -Bind '{0}' rejected: {1}" -f $Bind, $res.Reason) -ForegroundColor Red
    }
    exit 2
}

# 3. auth policy: non-loopback REQUIRES QWEN4_API_KEY from the environment (never argv).
#    The child's LLAMA_API_KEY is set ONLY from QWEN4_API_KEY, or removed so a production
#    Machine/User-scope key is never inherited by this tree.
$q4key = Get-Q4ApiKey
if (-not $Loopback -and -not $q4key) {
    Write-Host ("refusing to bind {0} with no {1}." -f $BindHost, $script:Q4ApiVar) -ForegroundColor Red
    Write-Host "  set it in the environment (never in a command line), e.g. (User scope):" -ForegroundColor Red
    Write-Host ("      setx {0} <the-key>   then open a NEW terminal" -f $script:Q4ApiVar) -ForegroundColor Red
    Write-Host "  or keep it local:  -Bind loopback (the default)" -ForegroundColor Red
    exit 2
}
if ($q4key) { $env:LLAMA_API_KEY = $q4key.Value } else { [Environment]::SetEnvironmentVariable('LLAMA_API_KEY', $null, 'Process') }

# 4. model verification (no blind promotion). Verified location == exec location:
#    Test-Q4ModelsVerified checks exactly $script:Q4Models\<file>, and the same path
#    goes into argv below. There is no knob that could split the two.
$mv = Test-Q4ModelsVerified
if ($mv -ne 'ok') {
    Write-Host ("refusing: model shards not verified ({0})." -f $mv) -ForegroundColor Red
    Write-Host ("  files must match the pinned manifest of {0}" -f $script:Q4Repo) -ForegroundColor Red
    Write-Host ("  in {0}, then run:" -f $script:Q4Models) -ForegroundColor Red
    Write-Host "      install.cmd -VerifyModels     # full SHA-256 pass, writes models.verified.txt" -ForegroundColor Red
    Write-Host "  manual download commands: README.md ('Model shards'). The model directory is" -ForegroundColor Red
    Write-Host "  managed outside these scripts; nothing here moves or re-verifies it." -ForegroundColor Red
    exit 2
}

# 5. launch ownership (REAL boots only): the process must be the one start.ps1 launched.
#    start records serve_pid = the spawned child's OWN PID (the process running this very
#    script), serve_ticks = its creation time, and owner_pid/owner_ticks = start's own
#    identity (the real parent). Verification:
#    - the passed nonce is exactly 32 hex chars,
#    - the CURRENT server.state (schema-valid, sentinel v1) carries it AND
#      serve_pid == MY OWN PID ($PID) - a copied token from another terminal names a
#      different process and fails here,
#    - my own creation ticks equal the recorded serve_ticks (PID-reuse defense),
#    - my actual parent PID (live CIM, strict) equals the recorded owner_pid,
#    - the recorded owner is ALIVE with its recorded ticks - a start that died cannot
#      leave an unowned boot behind (conservative refusal).
#    Dry runs skip this (they exec nothing). There is deliberately NO switch to bypass it.
if (-not $DryRun) {
    if ($RunToken -notmatch '^[0-9a-f]{32}$') {
        Write-Host 'refusing: real boots go through start.cmd - serve.cmd is for -DryRun and' -ForegroundColor Red
        Write-Host '  forensics only. A direct serve boot has no run ownership token, so the' -ForegroundColor Red
        Write-Host '  start gates (coexistence, port, GPU headroom, shared mutex) would be bypassed.' -ForegroundColor Red
        exit 5
    }
    $own = $null
    for ($t = 0; $t -lt 20; $t++) {        # bounded ~10 s wait while start completes the identity write
        $rd = Read-Q4State
        if ($rd.Status -eq 'corrupt' -or $rd.Status -eq 'unreadable') {
            Write-Host ("refusing: server.state is {0} ({1}) - corrupt/legacy state is never overwritten; resolve by hand." -f $rd.Status, $rd.Reason) -ForegroundColor Red
            exit 5
        }
        $stn = $rd.State
        if ($stn -and $stn['run_token'] -eq $RunToken -and [int]$stn['serve_pid'] -eq [int]$PID) { $own = $stn; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $own) {
        Write-Host ("refusing: current server.state does not record THIS process (pid {0}) under the given token -" -f $PID) -ForegroundColor Red
        Write-Host '  this serve was not the child a live start.cmd launched. Not booting.' -ForegroundColor Red
        exit 5
    }
    $myTicks = Get-Q4SelfTicks
    if (-not $myTicks -or $myTicks -ne [long]$own['serve_ticks']) {
        Write-Host 'refusing: recorded creation time does not match this process (identity drift) - not booting.' -ForegroundColor Red
        exit 5
    }
    $selfInfo = Get-Q4ProcInfo ([int]$PID)
    if ($selfInfo.Status -ne 'ok' -or [int]$selfInfo.Info.ParentProcessId -ne [int]$own['owner_pid']) {
        Write-Host 'refusing: my parent process is not the recorded launcher (owner_pid), or my identity is' -ForegroundColor Red
        Write-Host '  unreadable - token reuse from an unrelated launch. Not booting.' -ForegroundColor Red
        exit 5
    }
    $ownerLive = Open-Q4Process ([int]$own['owner_pid']) ([long]$own['owner_ticks'])
    if ($ownerLive.Proc) { $ownerLive.Proc.Dispose() }
    if ($ownerLive.State -ne 'ok') {
        Write-Host ("refusing: the recorded launcher (owner_pid {0}) is not alive with its recorded identity ({1}) -" -f $own['owner_pid'], $ownerLive.State) -ForegroundColor Red
        Write-Host '  a boot whose start died is not owned; not booting.' -ForegroundColor Red
        exit 5
    }
}

# ---- qdc disk prompt cache: per-configuration directory under <root>\cache ----------
# Production's PROFILES.md rule: every ctx layout, KV type and pin gets its own dir. The
# name carries ctx, split, batch x ubatch and KV types literally; -ot pins and the
# env-supplied ncmoe/kv-offload/moe-cache knobs (deliberately NOT serve.ps1 parameters -
# llama.cpp reads LLAMA_ARG_*) go into a short hash so layouts that differ only by them
# never share a cache directory.
$CacheId = ''
$CacheDiskDir = ''
if ($CacheDisk) {
    $SplitId = $(if ($Split) { $Split -replace '[^A-Za-z0-9.]', 'x' } else { 'nosplit' })
    $KvId    = $(if ($Kv) { $Kv } else { 'f16' })
    if ($KvV -and $KvV -ne $Kv) { $KvId += '-' + $KvV }
    $BuId    = '{0}x{1}' -f $(if ($Batch) { $Batch } else { 'def' }), $(if ($Ubatch) { $Ubatch } else { 'def' })
    $pinIn   = "$OvTensor|$env:LLAMA_ARG_N_CPU_MOE|$env:LLAMA_ARG_KV_OFFLOAD|$env:LLAMA_ARG_MOE_CACHE_MIB"
    # spec config joins the pin ONLY when non-default: with -SpecType none the hash (and so
    # the whole argv) stays byte-identical to the golden contract. Today a draft already
    # forces $CacheDisk off, so this is the guard for whoever re-enables it (untested path).
    if ($SpecType -ne 'none') { $pinIn += "|spec-$SpecType-n$SpecNMax$(if ($BackendSampling) { '-bs' } else { '' })" }
    $pinHex  = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash(
                   [System.Text.Encoding]::UTF8.GetBytes($pinIn))) -replace '-', ''
    $CacheId = 'q4-ctx{0}-{1}-{2}-{3}-pin{4}' -f $Ctx, $SplitId, $BuId, $KvId, $pinHex.Substring(0, 8).ToLowerInvariant()
    $CacheDiskDir = Join-Path $script:Q4Cache $CacheId
    if (-not (Test-Q4PathUnderRoot $CacheDiskDir)) { Write-Host 'internal error: cache dir escaped the root' -ForegroundColor Red; exit 3 }
}

# ---- assemble args ---------------------------------------------------------
$ModelPath = Join-Path $script:Q4Models $script:Q4ModelFiles[0].File
$A = @(
    '-m', $ModelPath
    '-c', "$Ctx"
    '-np', '1'                                   # one slot, always
    '--load-mode', 'mmap'                        # lazy mmap, always (b12973 spelling)
    '--spec-type', $SpecType                     # none (default) = MTP off; draft-mtp = opt-in
)
# draft flags AFTER the spec-type line: with -SpecType none nothing is added, so the
# default argv stays byte-identical to the golden contract (T37a).
if ($SpecType -ne 'none') { $A += @('--spec-draft-n-max', "$SpecNMax") }
if ($BackendSampling) { $A += '-bs' }            # -bs == --backend-sampling (arg.cpp)
$A += @(
    '--host', $BindHost, '--port', "$Port"
    '--alias', $Alias
)
if ($script:Q4Defaults.Jinja) { $A += '--jinja' }
$A += @('-ngl', $Ngl)
if ($Split)    { $A += @('--tensor-split', $Split) }
if ($OvTensor) { $A += @('-ot', $OvTensor) }
if ($Batch)    { $A += @('-b', "$Batch") }
if ($Ubatch)   { $A += @('-ub', "$Ubatch") }
if ($Kv)       { $A += @('-ctk', $Kv, '-ctv', $KvV) }
if ($CacheRam -ge 0) { $A += @('--cache-ram', "$CacheRam") }
if ($CacheDisk) { $A += @('--cache-disk', $CacheDiskDir, '--cache-disk-max-size', ("" + $script:Q4Defaults.CacheDiskMax)) }

$Final = @($A)      # no passthrough exists: the only argv that can be sent is the one above

# ---- assertions on the command that will exec ------------------------------
# (defense in depth against future edits, not against user input)
$flat = $Final -join ' '
if ($flat -match '--api-key|-api-key') { Write-Host 'internal error: api key must never be in argv' -ForegroundColor Red; exit 3 }
$reqArgs = @("--spec-type $SpecType", '--load-mode mmap', '-np 1', '--port', '--host', '--alias', $ModelPath)
if ($SpecType -ne 'none') { $reqArgs += "--spec-draft-n-max $SpecNMax" }
foreach ($reqTok in $reqArgs) {
    if ($flat.IndexOf($reqTok, [StringComparison]::Ordinal) -lt 0) { Write-Host "internal error: '$reqTok' missing from argv" -ForegroundColor Red; exit 3 }
}
# draft passthrough stays forbidden EXCEPT the single --spec-draft-n-max assembled above:
# the negative lookahead keeps --spec-draft-model / --spec-draft-hf / --spec-draft-p-min dead.
if ($flat -match '--cache-dir|--mmap|--no-mmap|--spec-draft(?!-n-max($|\s))') { Write-Host 'internal error: forbidden flag in argv' -ForegroundColor Red; exit 3 }
if ($CacheDisk) {
    if ($flat.IndexOf($CacheDiskDir, [StringComparison]::Ordinal) -lt 0) { Write-Host 'internal error: --cache-disk dir missing from argv' -ForegroundColor Red; exit 3 }
} elseif ($flat -match '--cache-disk') {
    Write-Host 'internal error: --cache-disk is a qdc-track flag only' -ForegroundColor Red; exit 3
}
if ($Final -notcontains $Alias) { Write-Host 'internal error: alias value missing from argv' -ForegroundColor Red; exit 3 }
foreach ($tok in $Final) {
    if ($tok -match '[\r\n"]') { Write-Host 'internal error: unsafe character in assembled argv' -ForegroundColor Red; exit 3 }
}

# SPEC field: 'off' for the default (record stays byte-identical), else the resolved draft
# config: draft-mtp:n<N> (+bs suffix when backend sampling is on).
$SpecId = $(if ($SpecType -eq 'none') { 'off' } else { 'draft-mtp:n{0}' -f $SpecNMax })
if ($BackendSampling) { $SpecId += '+bs' }
$Record = 'Q4 P=q6k CTX={0} NP=1 NGL={1} LOAD=mmap SPEC={12} CACHE_RAM={2} DISK={11} KV={3} SPLIT={4} PORT={5} BIND={6} ALIAS={7} AUTH={8} MODEL={9} BIN={10}' -f `
    $Ctx, $Ngl, $CacheRam, $(if ($Kv) { $Kv } else { 'f16' }), $(if ($Split) { $Split -replace '[^A-Za-z0-9.,/-]','' } else { 'default' }), `
    $Port, $BindHost, $Alias, $(if ($q4key) { 'yes' } else { 'no' }), $script:Q4ModelFiles[0].File, `
    $(if ($script:Q4BinKind -eq 'qdc') { 'qdc' } else { 'fixed' }), $(if ($CacheDisk) { 'on:' + $CacheId } else { 'off' }), $SpecId

if ($DryRun) {
    Write-Host $Record
    Write-Host ("url: baseUrl http://{0}:{1}/v1" -f $BindHost, $Port)
    Write-Host ('cmd: ' + $Exe + ' ' + $flat)
    exit 0
}

# ---- binary gates (real boots only) ----------------------------------------
if (-not (Test-Path -LiteralPath $Exe)) {
    Write-Host "missing $Exe - run install.cmd first" -ForegroundColor Red; exit 1
}
if (-not $NoVerify) {
    $ver = (Get-Q4Native -Exe $Exe -Arguments @('--version')) -join "`n"
    if ($script:Q4BinKind -eq 'qdc') {
        # fork pin: the merge of disk-cache-32303 into b12988 (source C:\ModelServe\qwen4-build\src)
        if ($ver -notmatch $script:Q4QdcCommit) {
            Write-Host ("refusing: $Exe does not report fork commit $script:Q4QdcCommit (qdc = b12988 + disk-cache-32303).") -ForegroundColor Red
            Write-Host ("  version output: " + (($ver | Select-String 'version|build|commit|unknown' | Select-Object -First 2) -join ' / ')) -ForegroundColor Red
            Write-Host '  stage the build from qwen4/build/build-qdc.cmd into C:\ModelServe\qwen4\llama-qdc, or -NoVerify to override knowingly.' -ForegroundColor Red
            exit 4
        }
    } elseif ($ver -notmatch '12973') {
        Write-Host "refusing: $Exe does not report build 12973 (pinned track)." -ForegroundColor Red
        Write-Host ("  version output: " + (($ver | Select-String 'version|build|unknown' | Select-Object -First 2) -join ' / ')) -ForegroundColor Red
        Write-Host '  run install.cmd to provision the pinned binaries, or -NoVerify to override knowingly.' -ForegroundColor Red
        exit 4
    }
    $probeFlags = @('--load-mode', '--spec-type', '--cache-ram', '--jinja', '--alias')
    if ($CacheDisk) { $probeFlags += @('--cache-disk', '--cache-disk-max-size') }
    if ($SpecType -ne 'none') { $probeFlags += '--spec-draft-n-max' }
    if ($BackendSampling) { $probeFlags += '-bs' }
    foreach ($f in $probeFlags) {
        $s = Test-Q4FlagSupport -Exe $Exe -Flag $f
        if ($s -ne 'supported') {
            Write-Host ("refusing: this binary lacks {0} ({1}) - an isolation guarantee cannot be delivered." -f $f, $s) -ForegroundColor Red
            exit 4
        }
    }
}

# Device order: NOT covered by -NoVerify (that switch skips probe-format risk, not physics).
# A positional --tensor-split against an inverted enumeration silently favours the wrong card.
if ($Split) {
    $devs = (Get-Q4Native -Exe $Exe -Arguments @('--list-devices')) -join "`n"
    if ($devs -notmatch "CUDA0:.*$([regex]::Escape($script:Q4Cuda0MustContain))") {
        Write-Host "REFUSING: CUDA0 is not $($script:Q4Cuda0MustContain), so -Split $Split favours the wrong card." -ForegroundColor Red
        Write-Host ($devs -replace '(?s)^.*Available devices', 'Available devices')
        Write-Host '  re-derive the split (or drop -Split); -NoVerify does NOT override this one.' -ForegroundColor Red
        exit 4
    }
}

# The fork parses --cache-disk BEFORE serving and REFUSES a missing directory, so it is
# created here (real boots only; the reparse chain is checked before and after). Entries
# hold prompt text in clear - same caution as logs (README).
if ($CacheDisk) {
    $badc = @(Get-Q4ReparseOffenders -Paths @($CacheDiskDir))
    if ($badc.Count) { Write-Host ('refusing: cache dir path compromised: ' + ($badc -join ', ')) -ForegroundColor Red; exit 4 }
    if (-not (Test-Path -LiteralPath $CacheDiskDir)) {
        try { New-Item -ItemType Directory -Force -Path $CacheDiskDir | Out-Null }
        catch { Write-Host ("refusing: cannot create cache dir ${CacheDiskDir}: " + $_.Exception.Message) -ForegroundColor Red; exit 4 }
    }
    $badc = @(Get-Q4ReparseOffenders -Paths @($CacheDiskDir))
    if ($badc.Count) { Write-Host ('refusing: cache dir compromised after creation: ' + ($badc -join ', ')) -ForegroundColor Red; exit 4 }
}

Write-Host $Record
$env:GGML_NO_TELEMETRY = '1'      # child inherits; belt for a future build swap

# ---- serialized native launch: suspended create -> publish -> resume ------------
# The native process is created SUSPENDED by Q4Launch.exe inside a kill-on-close Job
# Object. The helper publishes PID + creation ticks (from the real process handle) to
# a sentinel-checked file BEFORE the child runs anything; serve records that identity
# in server.state UNDER the shared mutex, and only then sets the resume event. A stop
# can therefore never race an unrecorded native process. If this wrapper dies at any
# point, the helper closes the job and the KERNEL kills the child - no orphans.
$outLog = Join-Path $script:Q4Logs 'server.out.log'
$errLog = Join-Path $script:Q4Logs 'server.err.log'

$why = Install-Q4Helper -SourceDir $PSScriptRoot
if ($why) { Write-Host ("refusing: native launch helper unavailable: " + $why) -ForegroundColor Red; exit 6 }

$specPath  = Join-Path $script:Q4Logs ("launch-$RunToken.spec")
$pubPath   = Join-Path $script:Q4Logs ("launch-$RunToken.pub")
$eventName = "Local\ModelServe-Qwen4-resume-$RunToken"
$bad = @(Get-Q4ReparseOffenders -Paths @($specPath, $pubPath))
if ($bad.Count) { Write-Host ('refusing: launch spec/pub path compromised: ' + ($bad -join ', ')) -ForegroundColor Red; exit 6 }
# The spec carries NO secrets (the API key is environment-only) and every argv element
# already passed the allowlist + control-char assertions above.
$specLines = @('# qwen4 launch spec v1',
    "wrapper_pid=$PID", "wrapper_ticks=$myTicks",
    "exe=$Exe", "workdir=$script:Q4ExeDir",
    "out_log=$outLog", "err_log=$errLog",
    "pub=$pubPath", "event=$eventName")
foreach ($a in $Final) { $specLines += ("arg=" + $a) }
try { Write-Q4AtomicLines -Path $specPath -Lines $specLines }
catch { Write-Host ("refusing: cannot write launch spec: " + $_.Exception.Message) -ForegroundColor Red; exit 6 }

$lock = Enter-Q4Mutex -TimeoutMs 10000
if (-not $lock.Held) {
    Write-Host 'refusing: could not take the start/stop mutex for the native launch - nothing was created.' -ForegroundColor Red
    exit 6
}
if ($lock.Abandoned) {
    Exit-Q4Mutex $lock
    Write-Host 'refusing: the start/stop mutex was ABANDONED (a previous holder died) - conservative recovery:' -ForegroundColor Red
    Write-Host '  no native process is created under a suspicious lock. Run stop.cmd / check.cmd, then retry.' -ForegroundColor Red
    exit 6
}
$srvPid = 0; $srvTicks = [long]0
try {
    # recheck coexistence + port UNDER the lock, excluding THIS launch's own records
    $refus = @(Get-Q4PrelaunchRefusals -Port $Port -NoGpu -ExcludeToken $RunToken -ExcludeServePid $PID)
    if ($refus.Count) {
        Write-Host 'refusing: prelaunch recheck under the lock failed - nothing was created:' -ForegroundColor Red
        $refus | ForEach-Object { Write-Host ("  " + $_) -ForegroundColor Red }
        exit 6
    }
    $rd = Read-Q4State
    if ($rd.Status -ne 'ok' -or $rd.State['run_token'] -ne $RunToken -or [int]$rd.State['serve_pid'] -ne [int]$PID) {
        Write-Host 'refusing: server.state no longer identifies this launch - nothing was created.' -ForegroundColor Red
        exit 6
    }
    if ([int]$rd.State['server_pid'] -gt 0) {
        Write-Host 'refusing: server.state already records a native server for this token (internal anomaly).' -ForegroundColor Red
        exit 6
    }
    # spawn the helper; its diagnostics inherit this wrapper's stderr (wrapper.err.log)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Q4Helper
    $psi.Arguments = '"' + $specPath + '"'
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $script:Q4ExeDir
    $helper = [System.Diagnostics.Process]::Start($psi)
    if (-not $helper -or -not $helper.Id) {
        Write-Host 'refusing: helper process returned no identity - nothing published.' -ForegroundColor Red
        exit 6
    }
    # bounded wait for the publication (helper creates suspended + writes pub fast)
    $pub = $null
    for ($t = 0; $t -lt 300; $t++) {
        if ($helper.HasExited) { break }
        $pub = Read-Q4LaunchPub -Path $pubPath
        if ($pub.Ok) { break }
        Start-Sleep -Milliseconds 100
    }
    if (-not $pub -or -not $pub.Ok) {
        $why2 = $(if ($pub) { $pub.Reason } else { 'no publication' })
        $hcode = $(if ($helper.HasExited) { $helper.ExitCode } else { 'still-running' })
        Write-Host ("refusing: native launch not published ({0}; helper exit={1}) - the suspended child, if any," -f $why2, $hcode) -ForegroundColor Red
        Write-Host '  was killed by the kill-on-close job when the helper exited. Nothing recorded.' -ForegroundColor Red
        if (-not $helper.HasExited) { try { $helper.Kill() } catch { } }
        exit 6
    }
    if ($pub.Exe -ne $Exe) {
        Write-Host 'refusing: published exe path differs from the verified exec path - identity anomaly.' -ForegroundColor Red
        try { $helper.Kill() } catch { }
        exit 6
    }
    # publish the native identity into server.state UNDER the mutex (read-modify-write)
    $rd.State['server_pid'] = $pub.Pid
    $rd.State['server_ticks'] = $pub.Ticks
    Write-Q4State $rd.State
    $srvPid = $pub.Pid; $srvTicks = $pub.Ticks
} finally { Exit-Q4Mutex $lock }

# ---- resume: only now, with the identity recorded, may the child run ------------
# The helper creates this event BEFORE writing the publication file, so seeing a valid
# pub guarantees the event exists - OpenExisting cannot race creation (T26e).
try {
    $ev = [System.Threading.EventWaitHandle]::OpenExisting($eventName)
    [void]$ev.Set(); $ev.Dispose()
} catch {
    Write-Host ("NOT RESUMED: cannot open the resume event ({0}) - the child stays suspended and the" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host '  kill-on-close job will destroy it when this wrapper exits. server.state keeps the identity.' -ForegroundColor Red
    exit 6
}
Remove-Item -LiteralPath $specPath, $pubPath -Force -ErrorAction SilentlyContinue
Write-Host ("native pid {0} published+resumed (suspended-create, kill-on-close job)" -f $srvPid)

# ---- wait: the helper exits with the child's code (or job-kills it on our death) --
$helper.WaitForExit()
$code = $helper.ExitCode
$helper.Dispose()
if ($code -ne 0) { Write-Host ("native server exited with code {0}" -f $code) -ForegroundColor Red }
exit $code
