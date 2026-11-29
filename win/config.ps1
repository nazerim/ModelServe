<#
  config.ps1  -  shared defaults for the native-Windows ModelServe scripts.

  Dot-sourced by serve.ps1, start.ps1, stop.ps1, check.ps1 and install-windows.ps1.
  This is the Windows twin of ../config.sh; the quant/tier table mirrors ../serve.sh so
  "Q=q5 TIER=max" means the same thing on both sides.

  WHY A SEPARATE TREE: the WSL server reads models from ext4 (~/.models) and cannot see
  them any other way; the native server needs them on NTFS. /mnt/* is 9P at ~127 MB/s, so
  a Windows-side path is not interchangeable with a WSL-side one. See win/README.md.
#>

$ErrorActionPreference = 'Stop'

# Root lives on NTFS by design. Overridable for testing without touching C:.
if ($env:MODEL_SERVE_ROOT) { $script:MSRoot = $env:MODEL_SERVE_ROOT } else { $script:MSRoot = 'C:\ModelServe' }
$script:MSBin     = Join-Path $script:MSRoot 'llama'
$script:MSModels  = Join-Path $script:MSRoot 'models'
$script:MSLogs    = Join-Path $script:MSRoot 'logs'
$script:MSPidFile = Join-Path $script:MSRoot 'server.pid'
$script:MSExe     = Join-Path $script:MSBin 'llama-server.exe'

# ---- disk-backed prompt cache -------------------------------------------
# Requires llama.cpp carrying upstream PR 28092 ("server : add --cache-dir for a persistent prompt
# cache", unmerged and unreviewed upstream). The pinned PREBUILT above has no --cache-dir, so
# serve.ps1 probes the binary it is about to exec and records the truth in its summary line rather
# than claiming a configuration that did not boot.
#
# SIZING, measured on this box with the production q4 profile on CUDA: entry = ~448 MiB fixed +
# ~46.1 KiB per cached token, fit from two points (704 and 30,400 tokens). Individual checkpoints
# measured 149.8 MiB and 240-243 MiB; what makes a real full-context entry 6-16 GiB is the
# checkpoint COUNT, which is exactly what -ctxcp/-cms bound below. Projecting the law onto a 137k or
# 196k session is arithmetic, not a measurement. The save is SYNCHRONOUS at ~0.93-0.96 s per GiB and
# is charged to the NEXT request.
$script:MSCacheDir    = Join-Path $script:MSRoot 'cache'   # serve.ps1 appends a full identity leaf
$script:MSCacheMaxMiB = 65536   # 64 GiB per identity dir; ~13 GiB entries means ~4-5 of them

# ---- checkpoint budget ---------------------------------------------------
# An entry is state + checkpoints, and a checkpoint is ~150-240 MiB for short spans and ~1.1 GiB at
# 196,608 context, so the checkpoint knobs - not prompt length - dominate both disk and the synchronous
# write. Measured on a live server with real pi sessions (before the q5 profile):
#   upstream defaults 32 / 8192 : entries 9.5 and 15.9 GiB, worst update stall 49.9 s, 31.6 GiB total
#   9 / 20480                  : entries 6.2 and 7.9  GiB, worst update stall 19.4 s, 14.2 GiB total
#   12 / 16384 (current)       : denser coverage than the above at modest size cost; not yet tabulated
#
# WHAT SPACING CANNOT DO, measured: prompt processing creates no checkpoints inside the prompt. A
# 23,731-token synthetic prefill produced exactly one checkpoint, at n_tokens = 42 (149.8 MiB), and
# the next two appeared only after generation (23,221 and 23,471, ~240 MiB each). The spread of
# checkpoints across a real session (19,894 / 43,960 / 67,506 at -cms 20480) is where DECODE walked,
# not a grid - so no -cms value can place a checkpoint under pi's ~19,517-token shared system-prompt
# boundary unless some session has already generated there. A brand-new session therefore pays full
# prefill once (~94k tokens, ~105 s measured); the tier makes every RETURN cheap (77,009 and 102,311
# tokens reused, f_keep = 1.000) and that is the win it actually delivers.
#
# Spacing is also reuse granularity: a hit lands on the last checkpoint before divergence, so the
# tail past the newest checkpoint is re-prefilled (measured 2,577-4,649 tokens at 20,480 spacing).
$script:MSCtxcp = 12       # --ctx-checkpoints / -ctxcp   (llama.cpp default: 32)
$script:MSCms   = 16384    # --checkpoint-min-step / -cms (llama.cpp default: 8192)

# The patched build is the DEFAULT binary (serve.ps1 falls back to the prebuilt only when the
# patched one is absent) because it is the only one with --cache-dir. $script:MSExe stays the pinned
# prebuilt path so install-windows.ps1 keeps describing the release track it downloads.
# Consequence, stated rather than hidden: a default boot is NOT the b11034 build that the ceilings
# and splits below were measured on, so serve.ps1 records which binary ran as BIN=<parent-dir> and
# the harness carries it in its rows.
# Source: https://github.com/nazerim/llama.cpp-disk-cache branch disk-cache-patch (PR 28092 applied
# on 911f6cd, unmodified). Recipe and measurements in win/README.md and that repo's FORK.md.
$script:MSExePatched = Join-Path $script:MSRoot 'llama-cuda28092\llama-server.exe'
$script:MSExe32303 = Join-Path $script:MSRoot 'llama-cuda32303\llama-server.exe'

# Build this whole track is pinned to. Same commit as the WSL tarball (verified: both
# report build 11034 / commit dc85f89c7), so every flag and sampler default matches.
$script:MSBuild = 'b11034'
$script:MSCuda  = '13.4'   # Windows ships CUDA 13.4 where Ubuntu ships 13.3; same major

# Pinned release assets. The windows-cuda zip is a COMPLETE toolset: the release workflow
# injects the windows-cpu binaries (llama-server.exe + CPU backends) into every backend zip,
# so there is no separate cpu download. Both zips are flat (no folder prefix inside).
$script:MSAssets = @(
    'llama-b11034-bin-win-cuda-13.4-x64.zip'
    'cudart-llama-bin-win-cuda-13.4-x64.zip'
)

# ---- profiles -------------------------------------------------------------
# A PROFILE is a bootable configuration: GGUF, context ceiling, prompt batch, KV types, device pins,
# image limits and the alias it advertises. Tier (small|medium|large|max) only picks a smaller window
# inside a profile. Measurements live in win/README.md.
#   OvTensor  -ot <pattern>=<device>; device is CPU, CUDA0 or CUDA1.
#   Split     -ts, a LAYER-COUNT fraction under -sm layer (66 units on this model).
#   KvDraft   -ctkd/-ctvd type for the MTP draft context.
#   Mm        mmproj device: cpu, 3080 (CUDA1) or cuda0.
#   CacheRam  --cache-ram MiB, the RAM prompt cache.
$script:MSProfiles = [ordered]@{
    # q5 is the default profile.
    q5 = @{ File = 'Qwen3.8-27B-UD-Q5_K_M.gguf'; Ceil = 262144; Split = '31,35'; Alias = 'qwen3.8-27b'
            Kv = 'q8_0'; KvV = 'q8_0'; KvDraft = 'q8_0'; OvTensor = 'blk.64.*=CUDA1,blk.32.*=CUDA0'; Mm = '3080'
            Batch = 8192; Ubatch = 256; ImageMin = 1024; ImageMax = 2048; MtmdBatch = 1024; CacheRam = 32768 }
    q4 = @{ File = 'Qwen3.8-27B-UD-Q4_K_XL.gguf'; Ceil = 262144; Split = '32,34'; Alias = 'qwen3.8-27b'
            Kv = 'q8_0'; KvV = 'q8_0'; KvDraft = 'q8_0'; OvTensor = 'blk.64.*=CUDA1'; Mm = '3080'
            Batch = 8192; Ubatch = 512; ImageMin = 1024; ImageMax = 2048; MtmdBatch = 1024; CacheRam = 32768 }
}

# Size presets WITHIN a profile. max = the profile's own measured ceiling.
$script:MSTiers = [ordered]@{
    small  = 32768
    medium = 98304
    large  = 163840
    max    = 0          # 0 = the profile's ceiling
}

# The card whose share is FIRST in --tensor-split, on both WSL and native Windows.
# Measured natively: --list-devices -> CUDA0 = 5070 Ti, CUDA1 = 3080 (same inversion as WSL).
# If this ever flips after a driver update, a "47,19" split silently puts 47 of the 66 layer units -
# most of a 12 GiB model - into a 10 GiB card, so serve.ps1 asserts it before launching.
$script:MSCuda0MustContain = '5070 Ti'

# Which adapter -Bind lan MUST use, as an InterfaceAlias prefix ('Ethernet', 'Wi-Fi', 'Realtek'...).
# Empty = auto-detect, and refuse when more than one adapter is a candidate. This box runs a PVC
# VPN adapter, and a VPN that raises its own default route is indistinguishable from the LAN in the
# routing table - so on a VPN day an unpinned auto-detect refuses to boot rather than guess.
# Set this once and the guess becomes a fact: same idea as MSCuda0MustContain above, which pins the
# CUDA device ORDER for exactly the same reason (a wrong silent pick looks healthy and serves nobody).
$script:MSLanAdapterPin = ''

# ---- helpers --------------------------------------------------------------

# Rotate the two server logs before a new boot, keeping $script:MSLogKeep generations.
# start.ps1 hands the child's streams to Start-Process -RedirectStandard*, which TRUNCATES on every
# launch, so before this there was exactly ONE boot of evidence alive at any time - and the pp and
# decode figures the READMEs quote come from "prompt eval time" lines in server.err.log, which is
# precisely the data that vanished the moment you wanted to compare two configurations.
# Renaming fails if the previous instance still holds the handle, and a logging nicety must never
# veto a boot, so each rename is individually guarded and a failure is reported rather than swallowed.
$script:MSLogKeep = if ($env:MS_LOG_KEEP) { [int]$env:MS_LOG_KEEP } else { 10 }
function Invoke-MSLogRotate {
    param([string]$Path, [int]$Keep = $script:MSLogKeep)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    if ($Keep -lt 1) { return '' }
    try {
        $oldest = "$Path.$Keep"
        if (Test-Path -LiteralPath $oldest) { Remove-Item -LiteralPath $oldest -Force -ErrorAction Stop }
        for ($i = $Keep - 1; $i -ge 1; $i--) {
            $src = "$Path.$i"; $dst = "$Path." + ($i + 1)
            if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop }
        }
        Move-Item -LiteralPath $Path -Destination "$Path.1" -Force -ErrorAction Stop
        return "$Path.1"
    } catch {
        return ('FAILED: ' + $_.Exception.Message)
    }
}

function Get-MSWslAddress {
    <#
      The Windows-side IPv4 of the Hyper-V switch that WSL NAT sits behind - i.e. the address
      WSL sees as its default gateway, and the one a native server must bind to for WSL to
      reach it. It is DYNAMIC: it can move after a reboot or a WSL update, so nobody should
      hardcode 172.25.240.1 into a config file. Returns $null when WSL has no adapter up.
    #>
    $nics = Get-NetIPAddress -InterfaceAlias 'vEthernet (WSL*' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Sort-Object -Property InterfaceMetric
    if (-not $nics) { return $null }
    $n = $nics | Select-Object -First 1
    return [pscustomobject]@{
        IP      = $n.IPAddress
        Prefix  = [int]$n.PrefixLength
        Alias   = $n.InterfaceAlias
        Subnet  = (Get-MSNetworkPrefix -IP $n.IPAddress -Prefix ([int]$n.PrefixLength))
    }
}

function Get-MSLanAddress {
    <#
      The IPv4 a client on the physical LAN reaches this box on - what -Bind lan binds and what a
      LAN firewall rule must open. Where Get-MSWslAddress can match an adapter by NAME (the Hyper-V
      switch is always 'vEthernet (WSL...'), the LAN adapter has no stable name on this box, so it
      is found by ROUTE: an adapter that carries a default route, holds a non-APIPA IPv4, and is
      up. A stale route on a disconnected adapter would otherwise be enough to win the election.

      Returns $null when there is no candidate at all, otherwise:
        .Ambiguous   $true when more than one adapter survived the filter and no pin chose one
        .Candidates  every survivor (alias / IP / subnet / metric) - printed verbatim on refusal
        .IP .Prefix .Alias .Subnet   present ONLY when .Ambiguous is $false
      Ambiguity is reported, never resolved by ranking: the lowest metric is a routing-table
      preference, not evidence about which network the operator means, and both answers advertise
      a different baseUrl.
    #>
    # Internal Hyper-V / loopback faces. A VPN adapter is deliberately NOT listed: see above.
    $skip = '^(Loopback|Default Switch|vEthernet \((Hyper-V|nat|Default|WSL)|' +
            'Loopback Pseudo-Interface)'
    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object -Property @{Expression='RouteMetric'; Ascending=$true},
                  @{Expression='InterfaceMetric'; Ascending=$true})
    $cands = @(); $seen = @{}
    foreach ($r in $routes) {
        $ad = Get-NetAdapter -InterfaceIndex $r.InterfaceIndex -ErrorAction SilentlyContinue
        if ($ad -and ("" + $ad.Status) -ne 'Up') { continue }
        $ips = @(Get-NetIPAddress -InterfaceIndex $r.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.InterfaceAlias -notmatch $skip })
        foreach ($n in $ips) {
            if ($seen.ContainsKey($n.IPAddress)) { continue }
            $seen[$n.IPAddress] = 1
            $cands += [pscustomobject]@{
                IP     = $n.IPAddress
                Prefix = [int]$n.PrefixLength
                Alias  = $n.InterfaceAlias
                Subnet = (Get-MSNetworkPrefix -IP $n.IPAddress -Prefix ([int]$n.PrefixLength))
                Metric = [int]$r.InterfaceMetric
            }
        }
    }
    if ($cands.Count -eq 0) { return $null }

    if ($script:MSLanAdapterPin) {
        $all = $cands
        $cands = @($cands | Where-Object { $_.Alias -like ($script:MSLanAdapterPin + '*') })
        if ($cands.Count -eq 0) {
            # A pin that matches nothing is a stale config, not an ambiguity: say it named the pin.
            return [pscustomobject]@{ Ambiguous = $true; Pin = $script:MSLanAdapterPin; Candidates = $all }
        }
    }
    if ($cands.Count -gt 1) {
        return [pscustomobject]@{ Ambiguous = $true; Candidates = $cands }
    }
    $c = $cands[0]
    return [pscustomobject]@{ Ambiguous = $false; Candidates = @($c);
                              IP = $c.IP; Prefix = $c.Prefix; Alias = $c.Alias; Subnet = $c.Subnet }
}

function Resolve-MSBind {
    <#
      ONE place that turns a -Bind keyword into an address, so serve.ps1's key gate, start.ps1's
      readiness poll, the advertised baseUrl and the firewall hint cannot drift apart. Before this
      existed, start.ps1 and serve.ps1 each carried their own copy of the mapping, and -Bind
      0.0.0.0 made start.ps1 poll and advertise a WILDCARD (http://0.0.0.0:8000) - which is not an
      address anyone can put in a client config.

        wsl / loopback / 127.x / a literal address   as before
        lan    the single physical-LAN IPv4 (Get-MSLanAddress), refusing if it cannot name one
        all    0.0.0.0: every face at once, so LAN and WSL clients are both served (the default)

      Returns $null after printing the reason, or an object:
        .BindHost     goes to --host
        .PollHost     what health/models get requested on (differs from BindHost only for 'all')
        .Faces        pre-formatted 'label : baseUrl http://...' lines for the ready banner
        .Hint         the one-shot elevated firewall command for LAN clients, '' when not needed
    #>
    param([string]$Bind = 'wsl', [int]$Port = 8000)
    $b = if ($Bind) { ("" + $Bind).Trim().ToLowerInvariant() } else { 'wsl' }

    function Face($label, $ip, $p) { ('{0,-10}: baseUrl http://{1}:{2}/v1' -f $label, $ip, $p) }
    function Refuse($why, $cands, $lanOnly) {
        Write-Host $why -ForegroundColor Red
        if ($cands) {
            foreach ($c in $cands) {
                Write-Host ('  candidate  {0,-28} {1}/{2}  metric {3}' -f $c.Alias, $c.IP, $c.Prefix, $c.Metric)
            }
        }
        if ($lanOnly) {
            Write-Host '  or name the adapter once:  $MSLanAdapterPin in win\config.ps1' -ForegroundColor Yellow
            Write-Host '  or bind it explicitly:     -Bind <ip>  |  or serve every face: -Bind all' -ForegroundColor Yellow
        }
        return $null
    }

    switch -Regex ($b) {
        '^loopback$|^127' {
            return [pscustomobject]@{ BindHost = '127.0.0.1'; PollHost = '127.0.0.1'; Keyword = 'loopback'
                                      Faces = @(Face 'this box' '127.0.0.1' $Port); Hint = '' }
        }
        '^all$|^any$|^0\.0\.0\.0$' {
            # The bind itself needs no adapter knowledge - 0.0.0.0 IS every adapter - so an
            # unnamed LAN or WSL address is a note, never a refusal. Polls 127.0.0.1, never the wildcard.
            $lan = Get-MSLanAddress
            $wsl = Get-MSWslAddress
            $faces = @()
            if ($lan -and -not $lan.Ambiguous) {
                $faces += Face 'from LAN' $lan.IP $Port
            } elseif ($lan) {
                Write-Host '  note: LAN adapter ambiguous, so no LAN baseUrl is printed. Candidates:' -ForegroundColor Yellow
                foreach ($c in $lan.Candidates) {
                    Write-Host ('        {0,-28} {1}/{2}' -f $c.Alias, $c.IP, $c.Prefix) -ForegroundColor Yellow
                }
            } else {
                Write-Host '  note: no default-route IPv4 adapter found - is the LAN cable up?' -ForegroundColor Yellow
            }
            if ($wsl) { $faces += Face 'from WSL' $wsl.IP $Port }
            $faces += Face 'this box' '127.0.0.1' $Port
            # LocalSubnet = the directly attached networks (LAN, WSL). The WSL subnet is named too, in case it is not local.
            $remote = 'LocalSubnet' + $(if ($wsl) { ',' + $wsl.Subnet } else { '' })
            $hint = ("New-NetFirewallRule -DisplayName 'ModelServe llama-server (LAN+WSL)' " +
                     "-Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port " +
                     "-RemoteAddress $remote -Profile Any")
            [Console]::Error.WriteLine('bind = 0.0.0.0  (every interface: LAN + WSL + local)')
            return [pscustomobject]@{ BindHost = '0.0.0.0'; PollHost = '127.0.0.1'; Keyword = 'all'
                                      Faces = $faces; Hint = $hint }
        }
        '^lan$|^ethernet$' {
            $lan = Get-MSLanAddress
            if (-not $lan) {
                return Refuse ('refusing -Bind lan: no default-route IPv4 adapter found - is the ' +
                               'LAN connected? (-Bind all serves every face without choosing)') $null $true
            }
            if ($lan.Ambiguous) {
                if ($lan.Pin) {
                    $msg = "refusing -Bind lan: the pinned adapter '$($lan.Pin)' is not up."
                } else {
                    $msg = 'refusing -Bind lan: more than one adapter carries a default route, so '
                    $msg += 'the LAN address is not uniquely determined. This is the PVC VPN adapter '
                    $msg += 'raising a route - do not guess which one the operator means.'
                }
                return Refuse $msg $lan.Candidates $true
            }
            # A LAN-only bind is UNMEASURED for WSL clients on this box: gotcha 3 in win\README.md
            # only ever proved WSL-origin traffic reaching the WSL adapter address, and whether
            # winnat presents a LAN-destined packet from the WSL /20 decides if the scoped rule
            # matches. Say so instead of implying 'both work'.
            [Console]::Error.WriteLine(("bind = {0}  ({1}, subnet {2})" -f $lan.IP, $lan.Alias, $lan.Subnet))
            return [pscustomobject]@{ BindHost = $lan.IP; PollHost = $lan.IP; Keyword = 'lan'
                Faces = @((Face 'from LAN' $lan.IP $Port),
                          'LAN-only bind: WSL reachability is unmeasured here - use -Bind all ' +
                          'if clients inside WSL must work too')
                Hint  = ("New-NetFirewallRule -DisplayName 'ModelServe llama-server (LAN)' " +
                         "-Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port " +
                         "-RemoteAddress {0} -Profile Any" -f $lan.Subnet) }
        }
        '^wsl$' {
            $addr = Get-MSWslAddress
            if (-not $addr) { return Refuse 'no vEthernet (WSL) adapter found - is WSL running?' $null $false }
            [Console]::Error.WriteLine(("bind = {0}  ({1}, subnet {2})" -f $addr.IP, $addr.Alias, $addr.Subnet))
            return [pscustomobject]@{ BindHost = $addr.IP; PollHost = $addr.IP; Keyword = 'wsl'
                                      Faces = @(Face 'from WSL' $addr.IP $Port); Hint = '' }
        }
        default {
            # A literal address: the caller already knows what they meant. Poll it, advertise it.
            return [pscustomobject]@{ BindHost = $b; PollHost = $b; Keyword = 'literal'
                                      Faces = @(Face 'from bind' $b $Port); Hint = '' }
        }
    }
}

function Get-MSNetworkPrefix {
    param([string]$IP, [int]$Prefix)
    # Zero the host bits per octet; no uint32 promotion traps on Windows PowerShell 5.1.
    $b = ([ipaddress]$IP).GetAddressBytes()
    for ($i = 0; $i -lt 4; $i++) {
        $keep = [Math]::Max(0, [Math]::Min(8, $Prefix - ($i * 8)))
        if ($keep -eq 8)        { $mask = 255 }
        elseif ($keep -eq 0)    { $mask = 0 }
        else                    { $mask = 256 - (1 -shl (8 - $keep)) }
        $b[$i] = [byte]([byte]$b[$i] -band [byte]$mask)
    }
    return ('{0}.{1}.{2}.{3}/{4}' -f $b[0], $b[1], $b[2], $b[3], $Prefix)
}

function Resolve-MSApiKey {
    <#
      The key, from wherever it actually persists. Never returned to the console by the
      callers, and never placed in argv: `--api-key <secret>` is readable by any process
      that can enumerate the command line, while llama.cpp also accepts LLAMA_API_KEY
      (common/arg.cpp sets that env var for the option), which only the child inherits.

      Order: this process, then User, then Machine. A key exported in one terminal is NOT
      visible to a Task Scheduler launch, so only the User/Machine scopes survive a reboot.
    #>
    foreach ($scope in @('Process', 'User', 'Machine')) {
        $v = [Environment]::GetEnvironmentVariable('LLAMA_API_KEY', $scope)
        if ($v) { return [pscustomobject]@{ Value = $v; Scope = $scope } }
    }
    return $null
}

# One shared probe, so serve.ps1's gate and check.ps1's report cannot drift apart.
function Test-MSFlagSupport {
    param([string]$Exe, [string]$Flag)
    if (-not (Test-Path $Exe)) { return 'exe absent' }
    $t = (Get-MSNative -Exe $Exe -Arguments @('--help')) -join "`n"
    # Match flag at line start OR after a comma+space (e.g., "-cdisk, --cache-disk PATH")
    if ($t -match ('(?m)(^\s*|,\s*)' + [regex]::Escape($Flag))) { return 'supported' }
    return ('NO (no {0} in --help)' -f $Flag)
}

function Get-MSNative {
    <#
      Run a native exe and return its output as plain strings, stdout AND stderr.

      Why this exists: llama.cpp writes routine information (--version, ggml backend loading,
      CUDA init) to STDERR. config.ps1 sets ErrorActionPreference='Stop', and in Windows
      PowerShell 5.1 a native command whose stderr is redirected with 2>&1 turns each stderr
      line into an ErrorRecord - which under 'Stop' ABORTS the script. So `--list-devices 2>&1`
      looked fine in an interactive test and would have killed every real launch. This lowers
      the preference for the duration of the call and flattens the records to their messages.
    #>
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

function Get-MSHealth {
    param([string]$Host_ = '127.0.0.1', [int]$Port = 8000, [int]$TimeoutSec = 10)
    # curl.exe (in System32 since Win10 1803) rather than Invoke-WebRequest: IWR on PS 5.1 adds
    # proxy auto-detection and its -TimeoutSec does not bound the TCP connect phase, so a poll
    # iteration against a still-loading server could stall far past the intended budget. curl
    # honours -m exactly, which is what makes start.ps1's deadline trustworthy.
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

# ---- process identity -----------------------------------------------------
# start.ps1 writes server.state (who it started, with creation times); stop.ps1 signals only what
# still matches it. A PID alone is not identity: Windows reuses PIDs. StartTime (creation) is.
$script:MSState = Join-Path $script:MSRoot 'server.state'

# The binary serve.ps1 execs. One resolver, so start.ps1 and serve.ps1 agree on the path.
function Resolve-MSExe {
    param([string]$Bin, [string]$Track)
    if ($Bin) { return [System.IO.Path]::GetFullPath($Bin) }
    if ($Track -eq 'prebuilt') { return $script:MSExe }
    if ($Track -eq '32303') { return $script:MSExe32303 }
    return $script:MSExePatched
}

# Creation time of a live PID, in UTC ticks.
function Get-MSTicks {
    param([int]$ProcId)
    $p = [System.Diagnostics.Process]::GetProcessById($ProcId)
    try { return $p.StartTime.ToUniversalTime().Ticks } finally { $p.Dispose() }
}

# 'ok' = the PID runs the process recorded. The Process object holds a handle, and while we hold
# it the PID cannot be reused, so a later signal or kill hits the same process we verified.
# Caller disposes .Proc. 'gone' = no such process. 'reused' = same PID, different creation time.
function Open-MSProcess {
    param([int]$ProcId, [long]$Ticks)
    $p = $null
    try { $p = [System.Diagnostics.Process]::GetProcessById($ProcId) } catch { return [pscustomobject]@{ State = 'gone'; Proc = $null } }
    $st = $null
    try { if (-not $p.HasExited) { $st = $p.StartTime.ToUniversalTime().Ticks } } catch { }
    if ($null -eq $st) { $p.Dispose(); return [pscustomobject]@{ State = 'gone'; Proc = $null } }
    if ($st -ne $Ticks) { $p.Dispose(); return [pscustomobject]@{ State = 'reused'; Proc = $null } }
    return [pscustomobject]@{ State = 'ok'; Proc = $p }
}

function Read-MSState {
    if (-not (Test-Path -LiteralPath $script:MSState)) { return $null }
    $h = @{}
    foreach ($l in (Get-Content -LiteralPath $script:MSState -ErrorAction SilentlyContinue)) {
        if ($l -match '^([a-z_]+)=(.*)$') { $h[$matches[1]] = $matches[2] }
    }
    return $h
}

function Write-MSState {
    param([hashtable]$S)
    $lines = @($S.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $S[$_] })
    Set-Content -LiteralPath $script:MSState -Value $lines -Encoding ASCII
}

# PIDs listening on $Port. Retries: an empty answer can be a slow query under AV, not a free port.
function Get-MSPortOwners {
    param([int]$Port, [int]$Tries = 1)
    for ($t = 0; $t -lt $Tries; $t++) {
        $o = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue |
               ForEach-Object { [int]$_.OwningProcess } | Sort-Object -Unique)
        if ($o.Count) { return $o }
        if ($t + 1 -lt $Tries) { Start-Sleep -Seconds 1 }
    }
    return @()
}

# True when $ProcId runs $Exe and has $AncestorPid among its parents (serve.ps1 -> Launcher -> server).
function Test-MSDescendant {
    param([int]$ProcId, [int]$AncestorPid, [string]$Exe)
    $c = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcId" -ErrorAction SilentlyContinue
    if (-not $c -or -not $c.ExecutablePath -or ($c.ExecutablePath -ine $Exe)) { return $false }
    $cur = [int]$c.ParentProcessId
    for ($i = 0; $i -lt 8 -and $cur -gt 0; $i++) {
        if ($cur -eq $AncestorPid) { return $true }
        $pc = Get-CimInstance Win32_Process -Filter "ProcessId=$cur" -ErrorAction SilentlyContinue
        if (-not $pc) { return $false }
        $cur = [int]$pc.ParentProcessId
    }
    return $false
}

# A process proves it is the SERVING llama-server only by its argv: model, host and port present, and
# no probe flag. Probes (--help, --list-devices) run from serve.ps1 for a few seconds and must never be
# taken for the server.
function Test-MSServingArgv {
    param([string]$CmdLine)
    if (-not $CmdLine) { return $false }
    $t = ' ' + $CmdLine + ' '
    if ($t -match '\s--help\s|\s--list-devices\s|\s-h\s') { return $false }
    return ($t -match '\s-m\s' -and $t -match '\s--host\s' -and $t -match '\s--port\s')
}

# All descendants of the roots (breadth-first, up to MaxDepth levels), as CIM process objects.
function Get-MSDescendants {
    param([int[]]$Roots, [int]$MaxDepth = 4)
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $out = @()
    $frontier = @($Roots)
    for ($d = 0; $d -lt $MaxDepth -and $frontier.Count; $d++) {
        $next = @()
        foreach ($c in $all) {
            if ($frontier -contains [int]$c.ParentProcessId) { $out += $c; $next += [int]$c.ProcessId }
        }
        $frontier = $next
    }
    return $out
}

# Descendants of the roots that run $Exe and whose argv proves they serve.
function Get-MSServingUnder {
    param([int[]]$Roots, [string]$Exe)
    return @(Get-MSDescendants -Roots $Roots | Where-Object {
        $_.ExecutablePath -and ($_.ExecutablePath -ieq $Exe) -and (Test-MSServingArgv $_.CommandLine) })
}
