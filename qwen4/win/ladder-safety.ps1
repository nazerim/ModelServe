<#
  qwen4/win/ladder-safety.ps1  -  DESIGN AND CHECKS ONLY for the future Qwen4
  context ladder (65536 / 131072 / 196608 / 262144) on native Windows, with the
  default layout plus two later-chosen layouts (marked pending).

  This is an ADDITIVE safety layer. It is a pure library: dot-sourcing it only
  defines functions and policy constants. It
    * starts nothing and never will (no child helpers, no native tool calls,
      no CIM/net queries, no file writes),
    * NEVER manages production: the plan's restore recipe is the Qwen4
      deployment's OWN explicit serving recipe (port 8001; today's actual
      baseline is the authenticated wildcard bind 0.0.0.0:8001 ctx 32768).
      C:\ModelServe\win / port 8000 is never a field, default, or fallback of
      anything here,
    * takes ALL of its inputs from the caller (recipes, GPU sample rows, the
      caller's clock and window) so every check is unit-testable with fake data,
    * retains for audit ONLY fixed-literal / enumerated / pattern-locked values:
      NO free-form user string survives into Retained, warnings, refusals or
      printed output (a user label is itself a credential-shaped risk), and
      rejected or unvalidated input is never echoed anywhere, and
    * REFUSES ladder execution UNCONDITIONALLY - even when every check passes.

  WHY THE UNCONDITIONAL REFUSAL IS NOT REMOVABLE FROM HERE: the abort model in
  LADDER-SAFETY.md requires (a) an INDEPENDENT pre-resume watchdog - a monitor
  outside this failure domain, integrated with the existing Q4Launch.exe job-
  object owner and the token-verified teardown - and (b) a PROVEN exact
  restoration to the retained Qwen4 restore recipe. Neither is integrated or
  proven. A passed plan is an AUDIT ARTEFACT, never a permission or a safety
  claim. Flipping execution on is a SEPARATE change: new integration code, its
  own tests, and a review of LADDER-SAFETY.md - nothing in this file may be
  reinterpreted to allow it.

  Conventions mirror config.ps1 / lifecycle.ps1: strict tri-state results, an
  unreadable/unknown/ambiguous answer always refuses, unknown keys are never
  accepted "for convenience", rejected free-form values are NEVER echoed back
  (they may themselves be secrets), and function names use the Q4Lad prefix so
  they cannot collide with the existing untracked scripts.
#>

# ---- policy constants (single source: LADDER-SAFETY.md explains each) ------
$script:Q4LadContexts            = @(65536, 131072, 196608, 262144)  # strict ORDER; note 196608 = 3x65536, deliberately NOT a power of two
$script:Q4LadRestoreCtxMax       = 262144   # power-of-two bound for the RESTORE recipe only (ladder rungs are the exact set above)
$script:Q4LadInitialFloorMiB     = 512      # required free VRAM per GPU, FIRST (arm) sample; below it pre-launch arming is REFUSED
$script:Q4LadAbortMiB            = 400      # any sample below this => abort
$script:Q4LadMaxPlausibleFreeMiB = 65536    # above this the reading is parser garbage
$script:Q4LadAckToken            = 'NO_CLIENTS_MAINTENANCE_WINDOW'   # the fixed literal; there is NO acknowledger-label field (a label could itself be a bare secret)
$script:Q4LadKvTypes             = @('f16', 'q8_0', 'q4_0', 'q4_1', 'bf16')
$script:Q4LadRecipeKeys          = @('Bind', 'Port', 'Ctx', 'Split', 'KvK', 'KvV', 'Layout')
$script:Q4LadUuidPattern         = '^GPU-[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
$script:Q4LadPciPattern          = '^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]$'
# FIXED ENUMERATIONS (nothing user-inventable). Growing any list is a deliberate
# module revision with its own tests - never a plan parameter:
$script:Q4LadCredEnvNames        = @('QWEN4_API_KEY')                                # the deployment's own credential variable, NAME only
$script:Q4LadChosenLayoutIds     = @('default')                                      # layouts usable in a recipe today
$script:Q4LadLayoutPlanNames     = @('default', 'pending-layout-1', 'pending-layout-2')
$script:Q4LadLoopbackBinds       = @('loopback', '127.0.0.1')                        # the only binds that do NOT need auth attestation

# ============================================================================
# Maintenance-window acknowledgement
# ============================================================================
# The exact fixed literal or nothing. There is deliberately NO acknowledger
# label parameter: a typed label is a free-form string that could itself be a
# secret, and this module retains/prints no user-typed text. busy/unknown/any
# other string refuses; the provided value is never echoed.
function Get-Q4LadAckRefusal {
    [CmdletBinding(PositionalBinding = $false)]
    param([string]$Ack)
    if ($null -eq $Ack -or ("" + $Ack).Trim() -eq '') {
        return 'maintenance acknowledgement missing: the plan requires the explicit token (LADDER-SAFETY.md); it is never inferred'
    }
    if (("" + $Ack).Trim() -cne $script:Q4LadAckToken) {
        return 'maintenance acknowledgement refused (busy/unknown/malformed or wrong token - only the exact literal passes; the provided value is not echoed)'
    }
    return ''
}

# ============================================================================
# Credential policy: fixed enumerated env-var NAME, never a value
# ============================================================================
# Empty means "not provided" and returns '' (whether absence is acceptable is
# decided per-bind by New-Q4LadderSafetyPlan: non-loopback recipes REQUIRE the
# attestation NAME). Only the fixed enumerated name passes; NAME=VALUE shapes
# and production LLAMA_API_KEY refuse; rejected content is never echoed.
function Get-Q4LadEnvVarNameRefusal {
    [CmdletBinding(PositionalBinding = $false)]
    param([string]$Name)
    if ($null -eq $Name -or ("" + $Name).Trim() -eq '') { return '' }     # absent, not invalid - the caller decides
    $n = ("" + $Name).Trim()
    if ($n.Contains('=')) { return 'credential field refused: NAME=VALUE shape - values never enter plans or logs; content not echoed' }
    if ($n -ceq 'LLAMA_API_KEY') { return 'production credential variable LLAMA_API_KEY must never appear in a qwen4 ladder plan (isolation contract)' }
    if ($n -cnotin $script:Q4LadCredEnvNames) { return ('credential variable refused: only the fixed names (' + ($script:Q4LadCredEnvNames -join ', ') + ') may attest auth; content not echoed') }
    return ''
}

# ============================================================================
# Explicit recipe validation (bind/port/ctx/split/KV/layout)
# ============================================================================
# BOTH recipes in the plan are QWEN4 recipes, given explicitly, field by
# field. Nothing is read from server.state, from a running process, or from
# any config - state-inference is exactly what this module forbids. This tree
# never manages production (win/PROFILES.md, port 8000): production is not a
# restorable target of the ladder, and port 8000 is refused for BOTH kinds.
# $Kind:
#   'restore' - the QWEN4 deployment's own restore recipe (what a future
#               aborted/completed run must return to). Today's ACTUAL baseline
#               is the authenticated wildcard bind: 0.0.0.0:8001, ctx 32768.
#               Bind may be loopback or any IPv4 literal (0.0.0.0 included);
#               Port MUST be 8001; Ctx is a power of two within 1024..262144.
#               A non-loopback bind REQUIRES auth attestation by the fixed
#               credential NAME (enforced in New-Q4LadderSafetyPlan).
#   'ladder'  - the recipe of a planned ladder step: Ctx MUST be exactly one
#               of the four rungs (65536/131072/196608/262144 - including
#               196608, which is deliberately NOT a power of two); Bind is
#               loopback or a literal IPv4; Port is any valid qwen4 port
#               except 8000.
# Every field is enumerated or pattern-locked (IPv4, integers, KV set, FIXED
# layout ids) - there is no free-form text slot in any recipe.
function Get-Q4LadRecipeRefusal {
    [CmdletBinding(PositionalBinding = $false)]
    param($Recipe, [string]$Kind = 'ladder')
    if ($Kind -cnotmatch '^(restore|ladder)$') { return 'internal error: unknown recipe kind' }
    if ($null -eq $Recipe) { return ("$Kind recipe missing: the plan requires the EXPLICIT recipe; nothing is inferred from state or from live processes") }
    if ($Recipe -isnot [hashtable]) { return "$Kind recipe refused: not a key/value map" }
    $missing = @($script:Q4LadRecipeKeys | Where-Object { -not $Recipe.ContainsKey($_) })
    if ($missing.Count) { return ("$Kind recipe incomplete - every field must be explicit (no state inference): missing " + ($missing -join ',')) }
    $extra = @($Recipe.Keys | Where-Object { $script:Q4LadRecipeKeys -notcontains ("" + $_) })
    if ($extra.Count) { return ("$Kind recipe carries unknown keys - refused conservatively; keys are never echoed") }
    # Bind: IPv4 literal (0.0.0.0 wildcard is the ACTUAL qwen4 baseline) or the
    # loopback keyword; keyword binds (wsl/lan/all/any/localhost) and hostnames
    # are refused. Non-loopback needs credential-name attestation (plan level).
    $b = ("" + $Recipe['Bind']).Trim().ToLowerInvariant()
    if ($b -cmatch '^(wsl|lan|all|any|localhost)$') { return "$Kind recipe refused: keyword bind is not an explicit IPv4 address" }
    if ($b -cne 'loopback' -and $b -notmatch '^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$') {
        return "$Kind recipe refused: bind is neither loopback nor a dotted IPv4 literal (value not echoed)"
    }
    # Port: int 1..65535; production's 8000 is never a qwen4 recipe port.
    $pv = 0
    if (-not [int]::TryParse(("" + $Recipe['Port']), [ref]$pv) -or $pv -lt 1 -or $pv -gt 65535) { return "$Kind recipe refused: Port not an integer in 1..65535" }
    if ($pv -eq 8000) { return "$Kind recipe refused: port 8000 is the PRODUCTION server port - this tree never manages production and never occupies or restores it" }
    if ($Kind -eq 'restore' -and $pv -ne 8001) { return 'restore recipe refused: the Qwen4 restore port is 8001 (deployment identity, win/README daily use); anything else cannot be what the ladder must return to' }
    # Ctx: ladder kind = exactly one planned rung (196608 included; power-of-
    # two alone is NOT the criterion). restore kind = power of two in range.
    $cv = 0
    if (-not [int]::TryParse(("" + $Recipe['Ctx']), [ref]$cv)) { return "$Kind recipe refused: Ctx not an integer" }
    if ($Kind -eq 'ladder') {
        if ($script:Q4LadContexts -notcontains $cv) { return "$Kind recipe refused: Ctx must be one of the planned ladder rungs ($($script:Q4LadContexts -join '/')); off-ladder sizes need a deliberate plan revision, not a recipe value" }
    } else {
        if ($cv -lt 1024 -or $cv -gt $script:Q4LadRestoreCtxMax -or (($cv -band ($cv - 1)) -ne 0)) { return "$Kind recipe refused: restore Ctx must be a power of two within 1024..$($script:Q4LadRestoreCtxMax)" }
    }
    # Split: EXACTLY two non-negative parts for this box's two GPUs.
    if (("" + $Recipe['Split']) -cnotmatch '^[0-9]{1,4},[0-9]{1,4}$') { return "$Kind recipe refused: Split must be two comma-separated integers (this box has exactly 2 GPUs; value not echoed)" }
    # KV types from the known set (mirrors the config.ps1 Kv allowlist).
    if (("" + $Recipe['KvK']) -cnotin $script:Q4LadKvTypes) { return "$Kind recipe refused: KvK outside the known KV set" }
    if (("" + $Recipe['KvV']) -cnotin $script:Q4LadKvTypes) { return "$Kind recipe refused: KvV outside the known KV set" }
    # Layout: FIXED enumerated ids only - a free-form label could be a bare
    # secret, so nothing here accepts invented names ('default' today; the
    # pending slots are not usable in a recipe until a module revision).
    if (("" + $Recipe['Layout']) -cnotin $script:Q4LadChosenLayoutIds) { return "$Kind recipe refused: Layout must be one of the fixed chosen-layout ids ($($script:Q4LadChosenLayoutIds -join ', ')); free-form labels are refused and never echoed" }
    return ''
}

# Canonical (validated-value) copy of a recipe for plan retention. Only ever
# called AFTER Get-Q4LadRecipeRefusal returned '': every field is then
# IPv4/integer/enum-shaped by construction, so retention cannot carry a
# user-typed or secret-shaped string.
function Get-Q4LadCanonicalRecipe {
    [CmdletBinding(PositionalBinding = $false)]
    param($Recipe)
    return @{
        Bind = (("" + $Recipe['Bind']).Trim().ToLowerInvariant())
        Port = [int]("" + $Recipe['Port'])
        Ctx  = [int]("" + $Recipe['Ctx'])
        Split = ("" + $Recipe['Split']).Trim()
        KvK = ("" + $Recipe['KvK']); KvV = ("" + $Recipe['KvV'])
        Layout = ("" + $Recipe['Layout']).Trim()
    }
}
function Test-Q4LadIsLoopbackBind {
    [CmdletBinding(PositionalBinding = $false)]
    param([string]$Bind)
    $b = ("" + $Bind).Trim().ToLowerInvariant()
    return ($b -in $script:Q4LadLoopbackBinds)
}

# ============================================================================
# Context ladder ordering (strict, no substitutions)
# ============================================================================
function Get-Q4LadContextOrderRefusal {
    [CmdletBinding(PositionalBinding = $false)]
    param([array]$Steps)
    $s = @($Steps)
    if ($s.Count -ne $script:Q4LadContexts.Count) {
        return ("context ladder must carry EXACTLY the " + $script:Q4LadContexts.Count + " planned steps in order; got " + $s.Count)
    }
    for ($i = 0; $i -lt $script:Q4LadContexts.Count; $i++) {
        $v = 0
        if (-not [int]::TryParse(("" + $s[$i]), [ref]$v) -or $v -ne $script:Q4LadContexts[$i]) {
            return ("context step $i must be $($script:Q4LadContexts[$i]) (ascending ladder order is fixed; reordering, replacing or adding steps - e.g. a 512k probe - is refused here; a future plan revises this module deliberately)")
        }
    }
    return ''
}

# ============================================================================
# Layout plan: one default (planned) + two later-chosen (pending)
# ============================================================================
# Names are FIXED enumerated ids ('default', 'pending-layout-1',
# 'pending-layout-2') - no user-invented label is ever accepted, retained, or
# echoed. Roles/statuses are enumerated. Allowed statuses are ONLY
# planned|pending: metric keys or 'measured' claims are refused (predictions
# must never masquerade as measurements). Refusals name the entry INDEX only.
function Get-Q4LadLayoutPlanRefusal {
    [CmdletBinding(PositionalBinding = $false)]
    param([array]$Layouts)
    $ls = @($Layouts)
    if ($ls.Count -ne 3) { return "layout plan must be exactly 3 entries (1 default + 2 later-chosen); got $($ls.Count)" }
    $def = 0; $pend1 = $false; $pend2 = $false
    $n = 0
    foreach ($e in $ls) {
        $n++
        if ($e -isnot [hashtable]) { return "layout entry ${n} refused: not a key/value map" }
        $keys = @($e.Keys | ForEach-Object { "" + $_ })
        $bad = @($keys | Where-Object { @('Name', 'Role', 'Status') -notcontains $_ })
        if ($bad.Count) { return "layout entry ${n} carries unknown keys (metrics/predictions have no place in a plan); keys not echoed" }
        foreach ($k in @('Name', 'Role', 'Status')) { if (-not $e.ContainsKey($k)) { return "layout entry ${n} missing required key $k" } }
        $name = "" + $e['Name']; $role = "" + $e['Role']; $status = "" + $e['Status']
        if ($name -cnotin $script:Q4LadLayoutPlanNames) { return "layout entry ${n} refused: Name is not one of the fixed enumerated layout ids; free-form names are never echoed" }
        if ($status -cnotmatch '^(planned|pending)$') { return "layout entry ${n} refused: Status outside planned|pending - a plan may not claim measured/validated results; name not echoed" }
        if ($role -ceq 'default') {
            if ($name -cne 'default') { return "layout entry ${n}: the default slot must carry the fixed Name 'default'" }
            if ($status -cne 'planned') { return "layout entry ${n}: the default layout must carry Status 'planned'" }
            $def++
        } elseif ($role -ceq 'additional') {
            if ($status -cne 'pending') { return "layout entry ${n}: the two later-chosen layouts must carry Status 'pending' (they are not chosen yet)" }
            if ($name -ceq 'pending-layout-1') { $pend1 = $true } elseif ($name -ceq 'pending-layout-2') { $pend2 = $true }
            else { return "layout entry ${n}: additional slots must use the fixed Names pending-layout-1/pending-layout-2; any other name is not echoed" }
        } else { return "layout entry ${n} refused: Role must be default or additional; content not echoed" }
    }
    if ($def -ne 1) { return "layout plan must carry exactly one default layout; got $def" }
    if (-not ($pend1 -and $pend2)) { return 'layout plan must carry exactly pending-layout-1 AND pending-layout-2 (the two later-chosen slots)' }
    return ''
}

# ============================================================================
# Expected GPU devices: explicit UUID + PCI pairs, exactly 2, unique
# ============================================================================
# The ladder never trusts a position, an index, or an enumeration order: the
# caller states the exact device PAIRS and every sample must match one pair.
# Uuid/Pci are pattern-locked hardware identifiers (fixed hex forms), not
# free-form labels.
function Get-Q4LadExpectedDevicesRefusal {
    [CmdletBinding(PositionalBinding = $false)]
    param([array]$Devices)
    $ds = @($Devices)
    if ($ds.Count -ne 2) { return "expected exactly the 2 documented GPUs (5070 Ti + 3080) as explicit device entries; got $($ds.Count) - refusing to guess" }
    $uuids = @(); $pcis = @()
    foreach ($d in $ds) {
        if ($d -isnot [hashtable]) { return 'device entry refused: not a key/value map' }
        $keys = @($d.Keys | ForEach-Object { "" + $_ })
        if (@($keys | Where-Object { @('Uuid', 'Pci') -notcontains $_ }).Count) { return 'device entry carries unknown keys - refused conservatively' }
        foreach ($k in @('Uuid', 'Pci')) { if (-not $d.ContainsKey($k) -or ("" + $d[$k]).Trim() -eq '') { return "device entry missing $k - explicit UUID and PCI are required for every expected device" } }
        if (("" + $d['Uuid']) -cnotmatch $script:Q4LadUuidPattern) { return 'device entry refused: Uuid does not match the GPU-<uuid> form (content not echoed)' }
        if (("" + $d['Pci']) -cnotmatch $script:Q4LadPciPattern) { return 'device entry refused: Pci does not match domain:bus:device.function (content not echoed)' }
        $uuids += ("" + $d['Uuid']); $pcis += ("" + $d['Pci'])
    }
    if (@($uuids | Sort-Object -Unique).Count -ne 2) { return 'expected devices refused: duplicate UUID (a device pair must be unique)' }
    if (@($pcis | Sort-Object -Unique).Count -ne 2) { return 'expected devices refused: duplicate PCI address (a device pair must be unique)' }
    return ''
}

# ============================================================================
# Strict GPU-sample verdict (pure: consumes caller-provided sample rows)
# ============================================================================
# Row format - exactly 7 comma-separated fields, no header line; '#' lines are
# comments, blanks are skipped:
#   seq,unix_ms,monotonic_ms,gpu_uuid,pci_bus,free_mib,sampler_io
# sampler_io: 'ok' | 'error'|'timeout'|'dead' (sampler reports not up -> ABORT)
# | anything else -> malformed -> ABORT.
# Fail-closed rules (threshold table in LADDER-SAFETY.md):
#   * CONTRACT: explicit caller clock NowMs AND explicit window start
#     WindowStartMs are both mandatory (0 => abort); absurdly small freshness
#     or gap windows are refused outright.
#   * PER DEVICE: at least MinSamplesPerDevice rows; the INITIAL row must sit
#     inside the declared window CLOSE (WindowStartMs <= unix <= WindowStartMs
#     + MaxArmDelayMs - a fresh LAST sample over a stale arm is never accepted,
#     and neither is a device whose first sample arrives long AFTER the window
#     began: the cards must be observed from the start of the window);
#     consecutive monotonic deltas must not exceed MaxGapMs (a sampler that
#     froze and resumed is dead-sampler evidence, not continuity); consecutive
#     WALL vs MONOTONIC elapsed deltas must agree within ClockTolMs (an
#     arbitrary disagreement is a clock jump or a fabricated row and can hide
#     an outage - rejected, fail closed); the LAST row must be within
#     FreshWindowMs of NowMs; seq/monotonic strictly increase, unix never goes
#     backwards, nothing is in the future.
#   * THRESHOLDS (the semantics the operator review fixed):
#       PRE-LAUNCH ARMING GATE (initial row): >=512 required; 400..511 =>
#         status 'target-miss' AND pre-launch arming REFUSED (loud warning,
#         never a pass, not a hard-abort); <400 => 'abort'.
#       DURING THE WINDOW (later rows): 400..511 => WARNING only (recorded
#         low-water mark, status unchanged); <400 => 'abort'.
#   * Malformed/duplicate/unknown-device/cross-paired rows => abort.
# Row content is NEVER echoed - only structure (row numbers, counts).
function Get-Q4LadGpuVerdict {
    [CmdletBinding(PositionalBinding = $false)]
    param([array]$RawLines, [array]$ExpectedDevices, [long]$NowMs, [long]$WindowStartMs,
          [int]$FreshWindowMs = 5000, [int]$MaxGapMs = 5000, [int]$MaxArmDelayMs = 5000,
          [int]$ClockTolMs = 1000, [int]$MinSamplesPerDevice = 2)
    $r = @{ Status = 'abort'; Reasons = @(); Warnings = @(); ArmingAllowed = $false; Devices = @() }
    if ($NowMs -le 0) { $r.Reasons += 'caller clock missing: NowMs (epoch ms) must be explicit - freshness is never judged against an assumed time'; return $r }
    if ($WindowStartMs -le 0) { $r.Reasons += 'window start missing: WindowStartMs (epoch ms) must be explicit - a fresh LAST sample cannot vouch for stale initial samples'; return $r }
    if ($WindowStartMs -gt $NowMs) { $r.Reasons += 'window start is after the caller clock - impossible window, abort'; return $r }
    if ($FreshWindowMs -lt 1000) { $r.Reasons += 'freshness window refused: below 1000 ms it cannot distinguish a slow sampler from a dead one'; return $r }
    if ($MaxGapMs -lt 1000) { $r.Reasons += 'max sample gap refused: below 1000 ms it cannot accommodate ordinary ~1 s sampler cadence'; return $r }
    if ($MaxArmDelayMs -lt 1000) { $r.Reasons += 'max arm delay refused: below 1000 ms the first-sample close from the window start is stricter than the sampler cadence it protects'; return $r }
    if ($ClockTolMs -lt 100) { $r.Reasons += 'clock tolerance refused: below 100 ms ordinary NTP slew and timer granularity would false-abort; a tolerance that accepts nothing is not a tolerance'; return $r }
    if ($MinSamplesPerDevice -lt 2) { $r.Reasons += 'min-samples refused: monotonicity needs at least 2 samples per device'; return $r }
    $devReason = Get-Q4LadExpectedDevicesRefusal -Devices $ExpectedDevices
    if ($devReason) { $r.Reasons += $devReason; return $r }
    $ds = @($ExpectedDevices)
    $idxByUuid = New-Object 'System.Collections.Generic.Dictionary[string,int]' ([System.StringComparer]::OrdinalIgnoreCase)
    $idxByPci  = New-Object 'System.Collections.Generic.Dictionary[string,int]' ([System.StringComparer]::OrdinalIgnoreCase)
    for ($i = 0; $i -lt $ds.Count; $i++) { $idxByUuid[("" + $ds[$i].Uuid)] = $i; $idxByPci[("" + $ds[$i].Pci)] = $i }
    $acc = @()
    for ($i = 0; $i -lt $ds.Count; $i++) {
        $acc += @{ Count = 0; LastSeq = [long](-1); LastMono = [long](-1); LastUnix = [long](-1); FirstUnix = [long](-1); FirstFree = -1; MinFree = 2147483647 }
    }
    $rows = @($RawLines)
    $seen = 0
    for ($li = 0; $li -lt $rows.Count; $li++) {
        $line = ("" + $rows[$li]).Trim()
        if ($line -eq '' -or $line.StartsWith('#')) { continue }
        $seen++
        $rowNo = $li + 1
        $p = $line -split ','
        if ($p.Count -ne 7) { $r.Reasons += ("row ${rowNo}: malformed - expected 7 comma-separated fields, got $($p.Count) (content not echoed)"); return $r }
        $seq = [long]0; if (-not [long]::TryParse($p[0].Trim(), [ref]$seq) -or $seq -lt 0) { $r.Reasons += "row ${rowNo}: seq is not a non-negative integer (content not echoed)"; return $r }
        $uni = [long]0; if (-not [long]::TryParse($p[1].Trim(), [ref]$uni) -or $uni -le 0) { $r.Reasons += "row ${rowNo}: unix_ms is not a positive integer (content not echoed)"; return $r }
        $mon = [long]0; if (-not [long]::TryParse($p[2].Trim(), [ref]$mon) -or $mon -lt 0) { $r.Reasons += "row ${rowNo}: monotonic_ms is not a non-negative integer (content not echoed)"; return $r }
        $uu = $p[3].Trim(); $pc = $p[4].Trim()
        if ($uu -cnotmatch $script:Q4LadUuidPattern) { $r.Reasons += "row ${rowNo}: uuid field does not match the GPU-<uuid> form (content not echoed)"; return $r }
        if ($pc -cnotmatch $script:Q4LadPciPattern) { $r.Reasons += "row ${rowNo}: pci field does not match domain:bus:device.function (content not echoed)"; return $r }
        if (-not $idxByUuid.ContainsKey($uu)) { $r.Reasons += "row ${rowNo}: uuid is not one of the explicitly expected devices (unknown device - the sample set is not this box's two cards)"; return $r }
        if (-not $idxByPci.ContainsKey($pc)) { $r.Reasons += "row ${rowNo}: pci is not one of the explicitly expected devices (unknown device)"; return $r }
        if ($idxByUuid[$uu] -ne $idxByPci[$pc]) { $r.Reasons += "row ${rowNo}: uuid and pci name DIFFERENT expected devices (cross-paired identity - tamper or enumeration bug)"; return $r }
        $di = $idxByUuid[$uu]
        $free = 0; if (-not [int]::TryParse($p[5].Trim(), [ref]$free) -or $free -lt 0 -or $free -gt $script:Q4LadMaxPlausibleFreeMiB) { $r.Reasons += ("row ${rowNo}: free_mib invalid or outside 0..$($script:Q4LadMaxPlausibleFreeMiB) (content not echoed)"); return $r }
        $io = $p[6].Trim().ToLowerInvariant()
        if ($io -ceq 'ok') { }
        elseif ($io -cmatch '^(error|timeout|dead)$') { $r.Reasons += "row ${rowNo}: sampler reported I/O status '$io' - the sampler is NOT up; aborting, a dead sampler is not a clean bill of health"; return $r }
        else { $r.Reasons += "row ${rowNo}: unknown sampler io token (content not echoed)"; return $r }
        if ($uni -gt $NowMs) { $r.Reasons += "row ${rowNo}: timestamp is in the FUTURE against the caller clock - abort"; return $r }
        $a = $acc[$di]
        if ($a.Count -gt 0) {
            if ($seq -le $a.LastSeq) { $r.Reasons += "row ${rowNo}: seq not strictly increasing for this device (duplicate or out-of-order row) - abort"; return $r }
            if ($mon -le $a.LastMono) { $r.Reasons += "row ${rowNo}: monotonic clock not strictly increasing for this device - abort"; return $r }
            if ($uni -lt $a.LastUnix) { $r.Reasons += "row ${rowNo}: unix timestamp went backwards for this device - abort"; return $r }
            $gap = $mon - $a.LastMono
            if ($gap -gt $MaxGapMs) { $r.Reasons += "row ${rowNo}: sampling gap of ${gap} ms exceeds the ${MaxGapMs} ms maximum - the sampler stopped and resumed; that is dead-sampler evidence, not continuity - abort"; return $r }
            # wall vs monotonic elapsed must agree within the documented clock
            # adjustment tolerance: an arbitrary disagreement (clock jump,
            # fabricated row, paused VM clock) can hide an outage behind a
            # passing monotonic delta - reject, fail closed.
            $skew = ($uni - $a.LastUnix) - $gap
            if ($skew -lt 0) { $skew = 0 - $skew }
            if ($skew -gt $ClockTolMs) { $r.Reasons += "row ${rowNo}: wall and monotonic elapsed times disagree by ${skew} ms (> ${ClockTolMs} ms tolerance) - clock jump or fabricated rows; the sample set is not trustworthy - abort"; return $r }
        }
        $a.Count++; $a.LastSeq = $seq; $a.LastMono = $mon; $a.LastUnix = $uni
        if ($a.Count -eq 1) { $a.FirstFree = $free; $a.FirstUnix = $uni }
        if ($free -lt $a.MinFree) { $a.MinFree = $free }
    }
    if ($seen -eq 0) { $r.Reasons += 'no sample rows: empty or comments-only input proves nothing about the GPUs - abort'; return $r }
    $miss = @()
    for ($i = 0; $i -lt $ds.Count; $i++) {
        $a = $acc[$i]
        $tag = ("device $($ds[$i].Uuid) / $($ds[$i].Pci)")
        if ($a.Count -eq 0) { $r.Reasons += "no samples at all for $tag - the sampler is not up for this GPU (dead/missing device) - abort"; return $r }
        if ($a.Count -lt $MinSamplesPerDevice) { $r.Reasons += "$tag carries only $($a.Count) sample(s) - cannot prove fresh + monotonic sampling - abort"; return $r }
        if ($a.FirstUnix -lt $WindowStartMs) { $r.Reasons += "$tag INITIAL sample ($($a.FirstUnix)) predates the declared window start ($WindowStartMs) - stale arm; last-only freshness never covers it - abort"; return $r }
        $armDelay = $a.FirstUnix - $WindowStartMs
        if ($armDelay -gt $MaxArmDelayMs) { $r.Reasons += "$tag first sample arrives ${armDelay} ms AFTER the window start (max $($MaxArmDelayMs) ms) - the GPU was not observed at the start of the window; the initial reading does not arm the gate - abort"; return $r }
        $age = $NowMs - $a.LastUnix
        if ($age -gt $FreshWindowMs) { $r.Reasons += "$tag last sample is STALE: ${age} ms behind the caller clock (window ${FreshWindowMs} ms) - abort"; return $r }
        if ($a.FirstFree -lt $script:Q4LadAbortMiB) { $r.Reasons += ("$tag initial free = $($a.FirstFree) MiB, below the $($script:Q4LadAbortMiB) MiB abort line - ABORT") }
        elseif ($a.FirstFree -lt $script:Q4LadInitialFloorMiB) {
            $mline = ("$tag initial free = $($a.FirstFree) MiB: inside $($script:Q4LadAbortMiB)..$($script:Q4LadInitialFloorMiB - 1) - TARGET-MISS: the $($script:Q4LadInitialFloorMiB) MiB PRE-LAUNCH ARMING requirement is not met, arming is REFUSED (loud warning, not an abort, never a pass)")
            $miss += $mline
        }
        if ($a.MinFree -lt $script:Q4LadAbortMiB -and $a.FirstFree -ge $script:Q4LadAbortMiB) { $r.Reasons += ("$tag dropped to $($a.MinFree) MiB mid-window, below the $($script:Q4LadAbortMiB) MiB abort line - ABORT") }
        if ($a.MinFree -ge $script:Q4LadAbortMiB -and $a.MinFree -lt $script:Q4LadInitialFloorMiB -and $a.FirstFree -ge $script:Q4LadInitialFloorMiB) { $r.Warnings += ("$tag dropped to $($a.MinFree) MiB mid-window (400..511): DURING-RUN WARNING - low headroom, not an abort at this stage; the live abort line stays 400") }
        $r.Devices += @{ Uuid = ("" + $ds[$i].Uuid); Pci = ("" + $ds[$i].Pci); Samples = $a.Count; InitialFreeMiB = $a.FirstFree; MinFreeMiB = $a.MinFree; FirstUnixMs = $a.FirstUnix; LastUnixMs = $a.LastUnix; LastSeq = $a.LastSeq }
    }
    if ($r.Reasons.Count) { $r.Status = 'abort'; $r.Reasons += $miss; return $r }
    $r.Reasons += $miss
    if ($miss.Count) { $r.Status = 'target-miss'; return $r }   # ArmingAllowed stays $false: pre-launch <512 REFUSES arming
    $r.Status = 'pass'; $r.ArmingAllowed = $true
    return $r
}

# ============================================================================
# Execution refusal (UNCONDITIONAL) + abort/recovery policy
# ============================================================================
function Get-Q4LadderExecutionRefusal {
    [CmdletBinding(PositionalBinding = $false)]
    param()
    return @(
        'LADDER EXECUTION REFUSED (unconditional, by design): the independent pre-resume watchdog required by LADDER-SAFETY.md is NOT integrated and NOT proven',
        'restoration of the retained EXPLICIT QWEN4 recipe (0.0.0.0:8001 ctx 32768 authenticated baseline) after an abort or a completed run is NOT integrated and NOT proven; this tree never manages production (win/PROFILES.md, port 8000) - production stays outside every ladder operation',
        'a passing plan from this module is an audit artefact only - it is never a safety claim; nothing in ladder-safety.ps1 can be flipped to allow execution'
    )
}
function Test-Q4LadderExecutionEnabled {
    [CmdletBinding(PositionalBinding = $false)]
    param()
    return [pscustomobject]@{ Enabled = $false; Reasons = @(Get-Q4LadderExecutionRefusal) }
}

# Abort/recovery policy as DATA (pure): what any future execution MUST wire
# up. Statuses are deliberately restricted to NOT-INTEGRATED / UNPROVEN forms;
# no field ever reads as done, safe, or runnable.
function Get-Q4LadAbortPolicy {
    [CmdletBinding(PositionalBinding = $false)]
    param()
    $items = @(
        @{ Component = 'independent-pre-resume-watchdog'; Status = 'NOT-INTEGRATED'
           Detail = 'a separate monitor OUTSIDE this script and outside the server watches the native child between the Q4Launch.exe suspended-create and the resume event, and can abort on its own; a script-side monitor inside the same failure domain cannot certify a safe run' },
        @{ Component = 'job-object-owner'; Status = 'NOT-INTEGRATED'
           Detail = 'abort must flow through the existing kill-on-close Job Object owner (serve.ps1 + Q4Launch.exe): closing the job handle lets the KERNEL destroy the child - no ad-hoc killing, no new kill paths' },
        @{ Component = 'token-verified-teardown'; Status = 'NOT-INTEGRATED'
           Detail = 'abort must call Invoke-Q4VerifiedTeardown (lifecycle.ps1) under the shared mutex with a run_token-verified server.state (sentinel v1); no state or any ambiguity means blocked/refused with state preserved, never a guess' },
        @{ Component = 'exact-qwen4-restoration'; Status = 'UNPROVEN'
           Detail = 'after an abort or a completed run, THIS deployment must return to the retained explicit Qwen4 restore recipe (the actual authenticated 0.0.0.0:8001 ctx-32768 baseline, or the recorded loopback equivalent); the stop -> restore -> verify cycle has never been exercised end to end, so it is not trusted; this tree never manages production (port 8000) - production is not a restoration target of the ladder' },
        @{ Component = 'watchdog-monitoring'; Status = 'NOT-INTEGRATED'
           Detail = 'the watchdog itself must be independently monitored (held handle checked from OUTSIDE the watchdog); an unmonitored monitor is not a safety property' },
        @{ Component = 'abort-threshold-actuation'; Status = 'NOT-INTEGRATED'
           Detail = 'the 400/512 MiB lines implemented here are PLAN-TIME checks over supplied samples; live actuation on the running ladder belongs to the watchdog, never to this module' }
    )
    return @{ Status = 'EXECUTION-REFUSED'; Items = $items
             Note = 'no combination of passing checks in this module may ever be reported as a safe run; a plan is never a permission' }
}

# ============================================================================
# Aggregate plan builder (pure): all checks + retention + unconditional refusal
# ============================================================================
# Unknown parameters die in the binder (PositionalBinding off, no
# passthrough). Retention rule (review-fixed): only FIXED-literal, enumerated,
# pattern-locked or canonical-numeric values are kept - no free-form user
# string is retained or echoed anywhere; the credential field is the fixed
# NAME (never a value), and any non-loopback recipe bind REQUIRES that
# attestation NAME to be present. ExecutionAllowed is always $false.
function New-Q4LadderSafetyPlan {
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [string]$Ack,
        $RestoreRecipe, $ActualRecipe,
        [string]$ApiKeyEnvVar,
        [array]$ContextSteps, [array]$Layouts,
        [array]$ExpectedDevices, [array]$RawLines,
        [long]$NowMs, [long]$WindowStartMs,
        [int]$FreshWindowMs = 5000, [int]$MaxGapMs = 5000, [int]$MaxArmDelayMs = 5000,
        [int]$ClockTolMs = 1000, [int]$MinSamplesPerDevice = 2
    )
    $refusals = @(); $warnings = @()
    $w = Get-Q4LadAckRefusal -Ack $Ack
    $ackOk = (-not $w); if ($w) { $refusals += $w }
    $w = Get-Q4LadRecipeRefusal -Recipe $RestoreRecipe -Kind 'restore'
    $restoreOk = (-not $w); if ($w) { $refusals += $w }
    $w = Get-Q4LadRecipeRefusal -Recipe $ActualRecipe -Kind 'ladder'
    $actualOk = (-not $w); if ($w) { $refusals += $w }
    $w = Get-Q4LadEnvVarNameRefusal -Name $ApiKeyEnvVar
    $envOk = (-not $w); if ($w) { $refusals += $w }
    $envProvided = (-not ($null -eq $ApiKeyEnvVar -or ("" + $ApiKeyEnvVar).Trim() -eq ''))
    $w = Get-Q4LadContextOrderRefusal -Steps $ContextSteps
    $stepsOk = (-not $w); if ($w) { $refusals += $w }
    $w = Get-Q4LadLayoutPlanRefusal -Layouts $Layouts
    $layOk = (-not $w); if ($w) { $refusals += $w }
    $w = Get-Q4LadExpectedDevicesRefusal -Devices $ExpectedDevices
    $devOk = (-not $w); if ($w) { $refusals += $w }
    # auth attestation: only VALIDATED recipes can raise the requirement, and
    # their Bind is then IPv4/loopback-shaped by construction (not user text).
    $authOk = $true; $nonLoop = @()
    if ($restoreOk -and -not (Test-Q4LadIsLoopbackBind -Bind ("" + $RestoreRecipe['Bind']))) { $nonLoop += 'restore' }
    if ($actualOk -and -not (Test-Q4LadIsLoopbackBind -Bind ("" + $ActualRecipe['Bind']))) { $nonLoop += 'step' }
    if ($nonLoop.Count -and -not ($envProvided -and $envOk)) {
        $authOk = $false
        $refusals += ('auth attestation missing: the ' + ($nonLoop -join ' + ') + ' recipe binds to a non-loopback address (the actual qwen4 baseline is authenticated 0.0.0.0:8001) - the plan must record the credential environment-variable NAME from (' + ($script:Q4LadCredEnvNames -join ', ') + ') to attest this; values are never accepted')
    }
    $gpu = Get-Q4LadGpuVerdict -RawLines $RawLines -ExpectedDevices $ExpectedDevices `
                               -NowMs $NowMs -WindowStartMs $WindowStartMs `
                               -FreshWindowMs $FreshWindowMs -MaxGapMs $MaxGapMs `
                               -MaxArmDelayMs $MaxArmDelayMs -ClockTolMs $ClockTolMs `
                               -MinSamplesPerDevice $MinSamplesPerDevice
    if ($gpu.Status -eq 'abort') { $refusals += ('GPU sample verdict ABORT: ' + (($gpu.Reasons | Select-Object -First 3) -join ' | ')) }
    if ($gpu.Status -eq 'target-miss') {
        $refusals += 'GPU PRE-LAUNCH ARMING REFUSED: initial free VRAM is inside 400..511 MiB on at least one device - the 512 MiB arming requirement is a target-miss, a loud warning, and NEVER a pass (details in Warnings)'
        $warnings += $gpu.Reasons
    }
    $warnings += @($gpu.Warnings)
    $retained = $null
    if ($ackOk -and $restoreOk -and $actualOk -and $envOk -and $stepsOk -and $layOk -and $devOk -and $authOk) {
        # Every retained value is fixed-literal, enumerated, pattern-locked or
        # numeric-canonical. No user-typed free text exists on this surface.
        $layCopy = @(
            @{ Name = 'default'; Role = 'default'; Status = 'planned' },
            @{ Name = 'pending-layout-1'; Role = 'additional'; Status = 'pending' },
            @{ Name = 'pending-layout-2'; Role = 'additional'; Status = 'pending' }
        )
        $devCopy = @($ExpectedDevices | ForEach-Object { @{ Uuid = ("" + $_['Uuid']).Trim(); Pci = ("" + $_['Pci']).Trim() } })
        $retained = @{
            AckToken       = $script:Q4LadAckToken          # the fixed literal - there is no acknowledger-label field at all
            RestoreRecipe  = Get-Q4LadCanonicalRecipe -Recipe $RestoreRecipe
            ActualRecipe   = Get-Q4LadCanonicalRecipe -Recipe $ActualRecipe
            ApiKeyEnvVar   = $(if ($envProvided) { $script:Q4LadCredEnvNames[0] } else { $null })   # canonical fixed NAME string (or absent); never a value
            AuthAttested   = $(if ($nonLoop.Count) { $true } else { $false })                        # TRUE = non-loopback bind attested by NAME above
            LayoutPlan     = $layCopy
            ContextLadder  = @($ContextSteps | ForEach-Object { [int]("" + $_) })
            DevicePairs    = $devCopy
        }
    }
    return [pscustomobject]@{
        Refusals          = @($refusals)
        Warnings          = @($warnings)
        GpuVerdict        = $gpu
        Retained          = $retained
        ExecutionAllowed  = $false
        ExecutionRefusal  = @(Get-Q4LadderExecutionRefusal)
        AbortPolicy       = Get-Q4LadAbortPolicy
        ContextLadder     = @($script:Q4LadContexts)
        InitialFloorMiB   = $script:Q4LadInitialFloorMiB
        AbortLineMiB      = $script:Q4LadAbortMiB
    }
}

# Plan-as-text for operator review: refusals, prominent warnings, the retained
# audit block, and the standing execution refusal. EVERY printed value is
# fixed-literal, enumerated, pattern-locked or numeric - no free-form user
# string can reach this output by construction.
function Format-Q4LadderSafetyPlan {
    [CmdletBinding(PositionalBinding = $false)]
    param($Plan)
    $lines = @()
    $lines += 'qwen4 LADDER SAFETY PLAN - design/checks only, NOT a permission to run'
    $lines += ('context ladder (fixed order): ' + ($Plan.ContextLadder -join ' -> '))
    $lines += 'layouts: exactly 1 default (planned) + 2 later-chosen slots (pending-layout-1/2, pending) - fixed enumerated ids, no measured/validated claim is allowed in a plan'
    $lines += ('sample gate: PRE-LAUNCH arming requires initial free >= ' + $Plan.InitialFloorMiB + ' MiB (400..511 = target-miss = arming REFUSED); ANY sample < ' + $Plan.AbortLineMiB + ' MiB = abort; 400..511 mid-window = warning; explicit window start, first sample within the arm-close, bounded gaps, wall/monotonic agreement within clock tolerance')
    $lines += ('gpu sample verdict: ' + $Plan.GpuVerdict.Status + ' | pre-launch arming: ' + $(if ($Plan.GpuVerdict.ArmingAllowed) { 'allowed' } else { 'REFUSED' }))
    foreach ($d in @($Plan.GpuVerdict.Devices)) {
        $lines += ('  - device ' + $d.Uuid + ' / ' + $d.Pci + ': samples=' + $d.Samples + ' initial=' + $d.InitialFreeMiB + ' min=' + $d.MinFreeMiB + ' firstUnix=' + $d.FirstUnixMs + ' lastUnix=' + $d.LastUnixMs + ' lastSeq=' + $d.LastSeq)
    }
    if (@($Plan.Warnings).Count) {
        $lines += ('WARNINGS (' + @($Plan.Warnings).Count + '):')
        foreach ($x in @($Plan.Warnings)) { $lines += ('  WARNING: ' + $x) }
    } else { $lines += 'warnings: none' }
    if (@($Plan.Refusals).Count) {
        $lines += ('plan refusals (' + @($Plan.Refusals).Count + '):')
        foreach ($x in @($Plan.Refusals)) { $lines += ('  - ' + $x) }
    } else {
        $lines += 'plan refusals: 0 - a complete, valid plan (still NOT a safety claim and NOT a permission)'
    }
    if ($Plan.Retained) {
        $rt = $Plan.Retained
        $lines += 'retained for audit (fixed/enumerated/pattern-locked fields only; no user-typed label is ever retained or printed):'
        $lines += ('  ack: ' + $rt.AckToken + ' (fixed literal; acknowledger labels do not exist in this schema)')
        $rr = $rt.RestoreRecipe; $ar = $rt.ActualRecipe
        $lines += ('  QWEN4 RESTORE recipe: bind=' + $rr.Bind + ' port=' + $rr.Port + ' ctx=' + $rr.Ctx + ' split=' + $rr.Split + ' kv=' + $rr.KvK + '/' + $rr.KvV + ' layout=' + $rr.Layout + '  (this tree never manages production)')
        $lines += ('  ladder step recipe:   bind=' + $ar.Bind + ' port=' + $ar.Port + ' ctx=' + $ar.Ctx + ' split=' + $ar.Split + ' kv=' + $ar.KvK + '/' + $ar.KvV + ' layout=' + $ar.Layout)
        if ($rt.AuthAttested) { $lines += ('  auth: attested by credential NAME only: ' + $rt.ApiKeyEnvVar + ' (non-loopback bind; no value exists or is printed anywhere)') }
        elseif ($rt.ApiKeyEnvVar) { $lines += ('  credential NAME provided: ' + $rt.ApiKeyEnvVar + ' (loopback recipes do not require attestation; no value exists in this plan)') }
        else { $lines += '  credential NAME: none (loopback-only plan - no auth attestation required)' }
        $lines += ('  layouts: ' + (($rt.LayoutPlan | ForEach-Object { $_.Name + '(' + $_.Status + ')' }) -join ', '))
        $lines += ('  devices: ' + (($rt.DevicePairs | ForEach-Object { $_.Uuid + '/' + $_.Pci }) -join ', '))
    } else {
        $lines += 'retained for audit: NOTHING (at least one input failed validation; untrusted input is never retained or echoed)'
    }
    $lines += 'EXECUTION: REFUSED'
    foreach ($x in @($Plan.ExecutionRefusal)) { $lines += ('  * ' + $x) }
    foreach ($it in @($Plan.AbortPolicy.Items)) { $lines += ('  [policy] ' + $it.Component + ' = ' + $it.Status) }
    return $lines
}
