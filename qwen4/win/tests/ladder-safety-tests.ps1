<#
  qwen4/win/tests/ladder-safety-tests.ps1  -  pure tests for ladder-safety.ps1.

  ALL inputs are fake in-memory values: the suite writes no files, creates no
  processes, compiles NOTHING (so the fixture-scratch rule - only unique
  children of C:\ModelServe\qwen4-test-scratch, never anything else executable -
  is trivially satisfied), and queries no OS state. BARE-SECRET CANARIES are
  fed through every input surface (ack, recipes, layout plan, env name, sample
  rows, devices) and asserted absent from refusals, warnings, retained fields
  and printed output: the schema retains/prints ONLY fixed literals, enumerated
  ids and pattern-locked/numeric values - user-typed labels no longer exist.

      powershell -NoProfile -ExecutionPolicy Bypass -File <this file>
  (from WSL, run through Windows powershell.exe with the wslpath-converted UNC
   path of this file, e.g.:
      /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -NoProfile `
        -ExecutionPolicy Bypass -File "$(wslpath -w this-file)" )

  Runs on Windows PowerShell 5.1 and PowerShell 7+. Exit 0 = all passed.
  Every module function uses PositionalBinding=$false - EVERY call here is
  named, including Format-Q4LadderSafetyPlan -Plan $x (regression L9c).
#>
$ErrorActionPreference = 'Stop'
$fail = 0; $pass = 0; $skip = 0
function Note($m) { Write-Host $m }
function Ok($n)   { $script:pass++; Write-Host ("PASS  {0}" -f $n) -ForegroundColor Green }
function Ko($n, $d) { $script:fail++; Write-Host ("FAIL  {0}: {1}" -f $n, $d) -ForegroundColor Red }
function Sk($n, $d) { $script:skip++; Write-Host ("SKIP  {0}: {1}" -f $n, $d) -ForegroundColor DarkYellow }

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'ladder-safety.ps1')

$canary1 = 'sekret-canary-4471'      # identifier-shaped ON PURPOSE: masking would not
$canary2 = 'sk-Ab3dF5gH7i9'          # destroy it, only non-echo can - so nothing echoes

# ---- fake device identities + row builder ----------------------------------
$devA = @{ Uuid = 'GPU-11111111-2222-3333-4444-555555555555'; Pci = '0000:01:00.0' }
$devB = @{ Uuid = 'GPU-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; Pci = '0000:0a:00.0' }
$devs = @($devA, $devB)
$T0 = [long]1764854400000     # fake epoch-ms base; caller clock AND window start are ALWAYS explicit
function Row($seq, $tOff, $mono, $dev, $free, $io) {
    if (-not $io) { $io = 'ok' }
    return "$seq,$($T0 + $tOff),$mono,$($dev.Uuid),$($dev.Pci),$free,$io"
}
function GoodRows { @( (Row 1 0 1000 $devA 800), (Row 2 800 1800 $devA 790),
                       (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) ) }
$NOW = $T0 + 1500
function Verdict($rows, [long]$ws = $T0, [long]$now = $NOW, [int]$gap = 0) {
    $g = @{ RawLines = $rows; ExpectedDevices = $devs; NowMs = $now; WindowStartMs = $ws }
    if ($gap -gt 0) { $g['MaxGapMs'] = $gap }
    return (Get-Q4LadGpuVerdict @g)
}

# valid shapes reused across groups. $realR is the ACTUAL qwen4 baseline the
# operator review fixed: authenticated wildcard bind 0.0.0.0:8001, ctx 32768.
$realR    = @{ Bind = '0.0.0.0'; Port = 8001; Ctx = 32768; Split = '50,50'; KvK = 'f16'; KvV = 'f16'; Layout = 'default' }
$loopR    = @{ Bind = 'loopback'; Port = 8001; Ctx = 32768; Split = '50,50'; KvK = 'q8_0'; KvV = 'q8_0'; Layout = 'default' }
$actualR  = @{ Bind = '127.0.0.1'; Port = 8001; Ctx = 65536; Split = '50,50'; KvK = 'q8_0'; KvV = 'q8_0'; Layout = 'default' }
$layOK  = @( @{ Name = 'default'; Role = 'default'; Status = 'planned' },
             @{ Name = 'pending-layout-1'; Role = 'additional'; Status = 'pending' },
             @{ Name = 'pending-layout-2'; Role = 'additional'; Status = 'pending' } )
$stepsOK = @(65536, 131072, 196608, 262144)

# ---------------------------------------------------------------------------
# L1: maintenance acknowledgement = FIXED literal only; no label field exists
if ((Get-Q4LadAckRefusal -Ack 'NO_CLIENTS_MAINTENANCE_WINDOW') -eq '') { Ok 'L1a-exact fixed ack token accepted' } else { Ko 'L1a-ack' 'valid ack refused' }
$badAck = @('', 'BUSY', 'UNKNOWN', 'no_clients_maintenance_window', 'maybe', $canary1, $canary2)
$l1 = $true
foreach ($a in $badAck) { $w = Get-Q4LadAckRefusal -Ack $a; if (-not $w -or $w.Contains($canary1) -or $w.Contains($canary2)) { $l1 = $false; Note ("  accepted or echoed at ack: status={0}" -f $(if (-not $w) { 'accepted' } else { 'echoed' })) } }
if ($l1) { Ok 'L1b-busy/unknown/wrong-case/bare-secret acks all refuse; NOTHING echoed (canaries absent)' } else { Ko 'L1b-ack' 'see lines above' }
$threw = $false
try { Get-Q4LadAckRefusal -Ack 'NO_CLIENTS_MAINTENANCE_WINDOW' -AckBy 'someone' } catch { $threw = $true }
if ($threw) { Ok 'L1c-the acknowledger-LABEL parameter no longer EXISTS (free-form user labels removed from the schema, binder-refused)' } else { Ko 'L1c-label' 'label parameter still accepted' }

# ---------------------------------------------------------------------------
# L2: BOTH recipes are explicit QWEN4 recipes; the ACTUAL authenticated
#     0.0.0.0:8001 baseline validates; production (8000) is never managed
if ((Get-Q4LadRecipeRefusal -Recipe $realR -Kind 'restore') -eq '') { Ok 'L2a-ACTUAL qwen4 baseline (authenticated 0.0.0.0:8001 ctx 32768) accepted as restore recipe' } else { Ko 'L2a-realbaseline' 'real wildcard-bind baseline refused' }
if ((Get-Q4LadRecipeRefusal -Recipe $loopR -Kind 'restore') -eq '') { Ok 'L2b-loopback restore recipe also valid (alternative deployment posture)' } else { Ko 'L2b-loopback' 'valid loopback recipe refused' }
if ((Get-Q4LadRecipeRefusal -Recipe $actualR -Kind 'ladder') -eq '') { Ok 'L2c-ladder step recipe accepted' } else { Ko 'L2c-actual' 'valid ladder recipe refused' }
$wr = Get-Q4LadRecipeRefusal -Recipe $null -Kind 'ladder'
if ($wr -match 'EXPLICIT' -and $wr -match 'inferred') { Ok 'L2d-missing recipe refused as state-inference (never read from server.state)' } else { Ko 'L2d-null' ("got='$wr'") }
$r = @{ Bind = '127.0.0.1'; Port = 8001; Ctx = 65536; Split = '50,50'; KvK = 'q8_0'; KvV = 'q8_0' }   # Layout omitted
if ((Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder') -match 'Layout') { Ok 'L2e-incomplete recipe refused (every field explicit)' } else { Ko 'L2e-partial' 'partial recipe accepted' }
$r = @{} + $actualR; $r['ExtraArgs'] = 'x'
$wr = Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder'
if ($wr -match 'unknown keys' -and -not $wr.Contains('ExtraArgs')) { Ok 'L2f-unknown recipe key refused conservatively, key name not echoed' } else { Ko 'L2f-extra' ("got='$wr'") }
$r = @{} + $realR; $r['Port'] = 8000
$wr0 = Get-Q4LadRecipeRefusal -Recipe $r -Kind 'restore'
$r = @{} + $actualR; $r['Port'] = 8000
$wr1 = Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder'
if ($wr0 -match 'PRODUCTION server port' -and $wr1 -match 'PRODUCTION server port') { Ok 'L2g-port 8000 refused for BOTH kinds (the ladder never manages or restores production)' } else { Ko 'L2g-port' ("$wr0 / $wr1") }
if ((Get-Q4LadRecipeRefusal -Recipe ( @{ Bind = 'loopback'; Port = 8002; Ctx = 32768; Split = '50,50'; KvK = 'q8_0'; KvV = 'q8_0'; Layout = 'default' } ) -Kind 'restore') -match 'restore port is 8001') { Ok 'L2h-restore recipe must be the deployment identity port 8001' } else { Ko 'L2h-restoreport' 'wrong restore port accepted' }

# ---------------------------------------------------------------------------
# L3: bind/split/ctx/kv/layout safety - ALL ladder rungs valid ctx (196608!)
foreach ($cx in $stepsOK) {
    $r = @{} + $actualR; $r['Ctx'] = $cx
    if ((Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder') -eq '') { Ok ("L3a-ladder rung accepted as recipe ctx: {0}" -f $cx) } else { Ko ("L3a-" + $cx) 'rung ctx refused (power-of-two rule must not block 196608)' }
}
if ((Get-Q4LadRecipeRefusal -Recipe ( @{ Bind = '10.1.2.3'; Port = 8001; Ctx = 196608; Split = '31,35'; KvK = 'q8_0'; KvV = 'q4_0'; Layout = 'default' } ) -Kind 'ladder') -eq '') { Ok 'L3b-196608 with literal-IPv4 bind and q4_0 fallback KV accepted' } else { Ko 'L3b-196608' 'rung recipe refused' }
foreach ($cv in @(33333, 512, 524288, 'x', 0, 32768)) {
    $r = @{} + $actualR; $r['Ctx'] = $cv
    if ((Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder') -match 'Ctx') { Ok ("L3c-off-rung ctx refused for ladder kind: {0}" -f $cv) } else { Ko ("L3c-" + $cv) 'accepted' }
}
if ((Get-Q4LadRecipeRefusal -Recipe ( @{ Bind = 'loopback'; Port = 8001; Ctx = 196608; Split = '50,50'; KvK = 'q8_0'; KvV = 'q8_0'; Layout = 'default' } ) -Kind 'restore') -match 'power of two') { Ok 'L3d-restore kind stays power-of-two bounded (196608 is a LADDER rung, not a restore default)' } else { Ko 'L3d-restorectx' 'accepted' }
foreach ($bb in @('lan', 'wsl', 'all', 'any', 'localhost', 'host.example', 'not an ip', 'C:\evil', $canary1)) {
    $r = @{} + $actualR; $r['Bind'] = $bb
    $w = Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder'
    if ($w -match 'bind' -and -not $w.Contains($canary1)) { Ok ("L3e-bind refused: {0}" -f $(if ($bb -eq $canary1) { '<canary>' } else { $bb })) } else { Ko ("L3e-" + $bb) 'accepted or echoed' }
}
foreach ($ss in @('50;calc', '50,50,50', '50', 'a,b', '-1,2', '50 50')) {
    $r = @{} + $actualR; $r['Split'] = $ss
    if ((Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder') -match 'Split') { Ok ("L3f-split refused: {0}" -f $ss) } else { Ko ("L3f-" + $ss) 'accepted' }
}
foreach ($kv in @('q9_9', 'Q8_0', '', 'q8_0 rm')) {
    $r = @{} + $actualR; $r['KvV'] = $kv
    if ((Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder') -match 'KvV') { Ok ("L3g-kv refused: {0}" -f $kv) } else { Ko ("L3g-" + $kv) 'accepted' }
}
$r = @{} + $actualR; $r['Port'] = '8001'
if ((Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder') -eq '') { Ok 'L3h-string-typed valid Port still parses' } else { Ko 'L3h-portstr' 'valid string port refused' }
# layout field is a FIXED enumerated id - no free-form labels (they could be secrets):
foreach ($ll in @('default-q5', 'my-profile', $canary1, $canary2, 'pending-layout-1', '')) {
    $r = @{} + $actualR; $r['Layout'] = $ll
    $w = Get-Q4LadRecipeRefusal -Recipe $r -Kind 'ladder'
    if ($w -match 'Layout' -and -not ($w.Contains($canary1) -or $w.Contains($canary2))) { Ok ("L3i-free-form/pending layout refused in a recipe: {0}" -f $(if ($ll -eq $canary1 -or $ll -eq $canary2) { '<canary>' } else { "[$ll]" })) } else { Ko ("L3i-" + $ll) 'accepted or echoed' }
}

# ---------------------------------------------------------------------------
# L4: credentials = fixed enumerated NAME only; empty = absent (attestation
#     requirement is decided per-bind by the plan builder)
if ((Get-Q4LadEnvVarNameRefusal -Name 'QWEN4_API_KEY') -eq '') { Ok 'L4a-QWEN4_API_KEY (the fixed NAME) accepted' } else { Ko 'L4a-envname' 'valid name refused' }
if ((Get-Q4LadEnvVarNameRefusal -Name '') -eq '') { Ok 'L4b-empty = absent (loopback plans may carry none; non-loopback refusal is plan-level)' } else { Ko 'L4b-empty' 'absent name treated as invalid' }
$bad4 = @( @('LLAMA_API_KEY', 'production var named'), @("QWEN4_API_KEY=$canary1", 'NAME=VALUE shape'), @('qwen4_api_key', 'lowercase'), @('PATH', 'generic var'), @('QWEN4_ANYTHING_ELSE', 'well-shaped but NOT enumerated'), @($canary2, 'bare secret as name') )
$l4 = $true
foreach ($c in $bad4) { $w = Get-Q4LadEnvVarNameRefusal -Name $c[0]; if (-not $w -or $w.Contains($canary1) -or $w.Contains($canary2)) { $l4 = $false; Note ("  accepted/echoed: '{0}'" -f $c[1]) } }
if ($l4) { Ok 'L4c-value-shaped / production / mis-cased / non-enumerated / bare-secret names all refused, nothing echoed' } else { Ko 'L4c-envrefuse' 'see lines above' }

# ---------------------------------------------------------------------------
# L5: strict context ordering
if ((Get-Q4LadContextOrderRefusal -Steps $stepsOK) -eq '') { Ok 'L5a-exact ladder 65536->131072->196608->262144 accepted' } else { Ko 'L5a-order' 'valid ladder refused' }
$bad5 = @( @(131072, 65536, 196608, 262144), @(65536, 131072, 262144), @(65536, 65536, 131072, 196608), @(65536, 131072, 196608, 262144, 524288), @() )
$l5 = $true
foreach ($c in $bad5) { if (-not (Get-Q4LadContextOrderRefusal -Steps $c)) { $l5 = $false; Note ("  accepted: [{0}]" -f ($c -join ',')) } }
if ($l5) { Ok 'L5b-reordered / short / duplicated / 512k-extended ladders all refused' } else { Ko 'L5b-order' 'see lines above' }

# ---------------------------------------------------------------------------
# L6: layout plan - fixed enumerated names, pending slots, no echo
if ((Get-Q4LadLayoutPlanRefusal -Layouts $layOK) -eq '') { Ok 'L6a-default(planned) + pending-layout-1/2(pending) accepted' } else { Ko 'L6a-layOK' 'valid layout plan refused' }
$l6 = @(
    @{ set = @( @{ Name = 'default'; Role = 'default'; Status = 'measured' }, $layOK[1], $layOK[2] ); why = 'measured status' },
    @{ set = @( @{ Name = 'default'; Role = 'default'; Status = 'planned'; ExpectedTps = 30 }, $layOK[1], $layOK[2] ); why = 'metric key' },
    @{ set = @( $layOK[0], $layOK[1] ); why = 'only one pending slot' },
    @{ set = @( $layOK[0], $layOK[1], $layOK[2], @{ Name = 'pending-layout-3'; Role = 'additional'; Status = 'pending' } ); why = 'four slots' },
    @{ set = @( @{ Name = 'chosen-later'; Role = 'additional'; Status = 'pending' }, $layOK[0], $layOK[2] ); why = 'non-enumerated additional name' },
    @{ set = @( @{ Name = 'free-form-default'; Role = 'default'; Status = 'planned' }, $layOK[1], $layOK[2] ); why = 'invented default name' },
    @{ set = @( @{ Name = $canary1; Role = 'default'; Status = 'planned' }, $layOK[1], $layOK[2] ); why = 'bare secret as layout name' },
    @{ set = @( @{ Name = 'default'; Role = 'default'; Status = $canary2 }, $layOK[1], $layOK[2] ); why = 'bare secret as status' }
)
$l6ok = $true
foreach ($c in $l6) {
    $w = Get-Q4LadLayoutPlanRefusal -Layouts $c.set
    if (-not $w) { $l6ok = $false; Note ("  accepted: {0}" -f $c.why) }
    if ($w -and ($w.Contains($canary1) -or $w.Contains($canary2))) { $l6ok = $false; Note ("  canary echoed: {0}" -f $c.why) }
}
if ($l6ok) { Ok 'L6b-non-enumerated names / bad statuses / metric keys / wrong counts all refused; bare-secret canaries never echoed' } else { Ko 'L6b-lay' 'see lines above' }

# ---------------------------------------------------------------------------
# L7: GPU sample parsing - arming semantics, window, gaps, dead/malformed
$v = Verdict (GoodRows)
if ($v.Status -eq 'pass' -and $v.ArmingAllowed -and -not $v.Reasons.Count -and -not $v.Warnings.Count -and $v.Devices.Count -eq 2) { Ok 'L7a-clean set: pass, arming allowed, no reasons/warnings' } else { Ko 'L7a-clean' ("status=$($v.Status) " + ($v.Reasons -join ' / ')) }
if ($v.Devices[0].InitialFreeMiB -eq 800 -and $v.Devices[1].MinFreeMiB -eq 695 -and $v.Devices[0].FirstUnixMs -eq $T0) { Ok 'L7b-measured initial/min/firstUnix recorded exactly (data, not predictions)' } else { Ko 'L7b-report' 'wrong report fields' }
$rev = @( (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695), (Row 1 0 1000 $devA 800), (Row 2 800 1800 $devA 790) )
$v = Verdict $rev
if ($v.Status -eq 'pass' -and $v.Devices[0].Uuid -eq $devA.Uuid) { Ok 'L7c-samples enumerated in swapped device order still parse by identity (UUID/PCI keyed, never positional)' } else { Ko 'L7c-order' $v.Status }
# EXACT initial-threshold semantics: 399 abort, 400/511 target-miss + ARMING REFUSED, 512 pass.
$th = @( @(399, 'abort', $false), @(400, 'target-miss', $false), @(511, 'target-miss', $false), @(512, 'pass', $true) )
foreach ($c in $th) {
    $rows = @( (Row 1 0 1000 $devA $c[0]), (Row 2 800 1800 $devA $c[0]), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
    $v = Verdict $rows
    $missTxt = ($v.Reasons -join ' ')
    $semantics = ($c[1] -ne 'target-miss') -or ($missTxt -match '512' -and $missTxt -match 'arming is REFUSED')
    if ($v.Status -eq $c[1] -and ($v.ArmingAllowed -eq $c[2]) -and $semantics) { Ok ("L7d-initial {0} MiB => {1}, arming allowed={2}" -f $c[0], $c[1], $c[2]) }
    else { Ko ("L7d-" + $c[0]) ("got=$($v.Status) arming=$($v.ArmingAllowed) :: $missTxt") }
}
$rows = @( (Row 1 0 1000 $devA 800), (Row 2 800 1800 $devA 399), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
$v = Verdict $rows
if ($v.Status -eq 'abort') { Ok 'L7e-mid-window drop below 400 MiB aborts' } else { Ko 'L7e-drop' $v.Status }
$rows = @( (Row 1 0 1000 $devA 800), (Row 2 800 1800 $devA 450), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
$v = Verdict $rows
if ($v.Status -eq 'pass' -and $v.ArmingAllowed -and @($v.Warnings).Count -eq 1 -and $v.Warnings[0] -match 'WARNING' -and $v.Devices[0].MinFreeMiB -eq 450) { Ok 'L7f-mid-window 400..511 = prominent DURING-RUN WARNING, never folded into "all good"' } else { Ko 'L7f-lowmark' ("status=$($v.Status) warn=$(@($v.Warnings).Count)") }
# window coverage: stale INITIAL (fresh last cannot cover it) and huge GAPS
$ws = @( (Row 1 -60000 1000 $devA 800), (Row 2 1400 61400 $devA 790), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
$v = Verdict $ws $T0 $NOW 65000
if ($v.Status -eq 'abort' -and ($v.Reasons -join ' ') -match 'predates the declared window start') { Ok 'L7g-stale INITIAL sample aborts even when the LAST sample is fresh (explicit window start)' } else { Ko 'L7g-stalearm' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
$gp = @( (Row 1 0 1000 $devA 800), (Row 2 60000 61000 $devA 790) )
$v = Verdict $gp $T0 ($T0 + 61000)
if ($v.Status -eq 'abort' -and ($v.Reasons -join ' ') -match 'sampling gap') { Ok 'L7h-huge monotonic gap (sampler froze then resumed) aborts at the default max gap' } else { Ko 'L7h-gap' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
$st = @( (Row 1 0 1000 $devA 800), (Row 2 800 1800 $devA 790), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
$v = Get-Q4LadGpuVerdict -RawLines $st -ExpectedDevices $devs -NowMs ($T0 + 20000) -WindowStartMs $T0
if ($v.Status -eq 'abort' -and ($v.Reasons -join ' ') -match 'STALE') { Ok 'L7i-stale LAST sample aborts against the caller clock' } else { Ko 'L7i-stale' $v.Status }
# malformed / missing / duplicate rows (content canary never echoed):
$bad7 = @(
    @{ n = 'wrong field count';       rows = @((Row 1 0 1000 $devA 800) + ',extra') },
    @{ n = 'non-integer seq';         rows = @("x,0,1000,$($devA.Uuid),$($devA.Pci),800,ok") },
    @{ n = 'non-integer free';        rows = @("1,$T0,1000,$($devA.Uuid),$($devA.Pci),bad,ok") },
    @{ n = 'canary in malformed free'; rows = @("1,$T0,1000,$($devA.Uuid),$($devA.Pci),$canary1,ok") },
    @{ n = 'canary in uuid field';    rows = @("1,$T0,1000,$canary2,$($devA.Pci),800,ok") },
    @{ n = 'canary in io field';      rows = @("1,$T0,1000,$($devA.Uuid),$($devA.Pci),800,$canary2") },
    @{ n = 'free out of range';       rows = @((Row 1 0 1000 $devA 70000)) },
    @{ n = 'unknown device uuid';     rows = @((Row 1 0 1000 $devA 800), '2,' + ($T0 + 800) + ",1800,GPU-99999999-2222-3333-4444-555555555555,$($devB.Pci),700,ok") },
    @{ n = 'cross-paired uuid/pci';   rows = @("1,$T0,1000,$($devA.Uuid),$($devB.Pci),800,ok") },
    @{ n = 'uuid form broken';        rows = @("1,$T0,1000,GPU-zzz,$($devA.Pci),800,ok") },
    @{ n = 'io token error';          rows = @((Row 1 0 1000 $devA 800 'error')) },
    @{ n = 'io token dead';           rows = @((Row 1 0 1000 $devA 800 'dead')) },
    @{ n = 'io token unknown';        rows = @((Row 1 0 1000 $devA 800 'weird')) },
    @{ n = 'duplicate seq';           rows = @((Row 1 0 1000 $devA 800), (Row 1 800 1800 $devA 790)) },
    @{ n = 'seq decreasing';          rows = @((Row 2 0 1000 $devA 800), (Row 1 800 1800 $devA 790)) },
    @{ n = 'monotonic decreasing';    rows = @((Row 1 0 1800 $devA 800), (Row 2 800 1000 $devA 790)) },
    @{ n = 'unix going backwards';    rows = @((Row 1 900 1000 $devA 800), (Row 2 0 1800 $devA 790)) },
    @{ n = 'future timestamp';        rows = @((Row 1 60000 1000 $devA 800), (Row 2 61000 1800 $devA 790)) },
    @{ n = 'device missing (dead)';   rows = @( (Row 1 0 1000 $devA 800), (Row 2 800 1800 $devA 790) ) },
    @{ n = 'single sample per device'; rows = @( (Row 1 0 1000 $devA 800), (Row 1 100 900 $devB 700) ) },
    @{ n = 'comments only';           rows = @('# header', '', '# sampler note') },
    @{ n = 'no rows at all';          rows = @() }
)
$l7m = $true
foreach ($c in $bad7) {
    $v = Verdict $c.rows
    if ($v.Status -ne 'abort') { $l7m = $false; Note ("  NOT aborted: {0} (status=$($v.Status))" -f $c.n) }
    foreach ($x in ($v.Reasons + $v.Warnings)) { if ($x.Contains($canary1) -or $x.Contains($canary2)) { $l7m = $false; Note ("  canary echoed in: {0}" -f $c.n) } }
}
if ($l7m) { Ok 'L7j-malformed/duplicate/future/dead/missing/out-of-range rows all ABORT; sample content (incl. canaries) never echoed' } else { Ko 'L7j-rows' 'see lines above' }
$bad7b = @(
    @{ n = 'one device expected'; d = @($devA) },
    @{ n = 'three devices expected'; d = @($devA, $devB, @{ Uuid = 'GPU-77777777-2222-3333-4444-555555555555'; Pci = '0000:02:00.0' }) },
    @{ n = 'duplicate uuid'; d = @($devA, @{ Uuid = $devA.Uuid; Pci = '0000:0b:00.0' }) },
    @{ n = 'duplicate pci'; d = @($devA, @{ Uuid = $devB.Uuid; Pci = $devA.Pci }) },
    @{ n = 'pci missing'; d = @($devA, @{ Uuid = $devB.Uuid }) }
)
$l7b = $true
foreach ($c in $bad7b) {
    $v = Get-Q4LadGpuVerdict -RawLines (GoodRows) -ExpectedDevices $c.d -NowMs $NOW -WindowStartMs $T0
    if ($v.Status -ne 'abort') { $l7b = $false; Note ("  NOT aborted: {0}" -f $c.n) }
}
if ($l7b) { Ok 'L7k-expected-device set must be exactly 2 unique UUID+PCI pairs (1, 3, duplicates, or missing field abort)' } else { Ko 'L7k-devices' 'see lines above' }
if ((Get-Q4LadGpuVerdict -RawLines (GoodRows) -ExpectedDevices $devs -NowMs 0 -WindowStartMs $T0).Status -eq 'abort') { Ok 'L7l-missing caller clock (NowMs=0) aborts - freshness never guessed' } else { Ko 'L7l-clock' 'accepted without a clock' }
if ((Get-Q4LadGpuVerdict -RawLines (GoodRows) -ExpectedDevices $devs -NowMs $NOW -WindowStartMs 0).Status -eq 'abort') { Ok 'L7m-missing window start aborts - a fresh LAST sample never covers stale initials' } else { Ko 'L7m-window' 'accepted without a window' }
if ((Get-Q4LadGpuVerdict -RawLines (GoodRows) -ExpectedDevices $devs -NowMs $NOW -WindowStartMs $T0 -FreshWindowMs 500).Status -eq 'abort') { Ok 'L7n-absurd freshness window refused' } else { Ko 'L7n-fresh' 'accepted' }
if ((Get-Q4LadGpuVerdict -RawLines (GoodRows) -ExpectedDevices $devs -NowMs $NOW -WindowStartMs $T0 -MaxGapMs 500).Status -eq 'abort') { Ok 'L7o-absurd max gap refused' } else { Ko 'L7o-gapcfg' 'accepted' }
# ARM-CLOSE: first sample may not begin arbitrarily late after WindowStartMs (review HIGH 1).
# Exact boundary: delay == MaxArmDelayMs (5000) accepted; 5001 aborts.
$ac1 = @( (Row 1 5000 5000 $devA 800), (Row 2 5100 5100 $devA 790), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
$v = Verdict $ac1 $T0 ($T0 + 5500)
if ($v.Status -eq 'pass' -and $v.Devices[0].FirstUnixMs -eq ($T0 + 5000)) { Ok 'L7p-arm delay EXACTLY at the 5000 ms boundary accepted' } else { Ko 'L7p-armclose-bound' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
$ac2 = @( (Row 1 5001 5001 $devA 800), (Row 2 5101 5101 $devA 790), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
$v = Verdict $ac2 $T0 ($T0 + 5600)
if ($v.Status -eq 'abort' -and ($v.Reasons -join ' ') -match 'first sample arrives 5001 ms AFTER the window start') { Ok 'L7q-arm delay one ms past the boundary aborts (device not observed at window open)' } else { Ko 'L7q-armclose-over' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
if ((Get-Q4LadGpuVerdict -RawLines (GoodRows) -ExpectedDevices $devs -NowMs $NOW -WindowStartMs $T0 -MaxArmDelayMs 500).Status -eq 'abort') { Ok 'L7r-absurd arm delay refused (tighter than sampler cadence)' } else { Ko 'L7r-armcfg' 'accepted' }
# WALL vs MONOTONIC agreement (review HIGH 2): disagreement beyond the
# documented tolerance fails closed - BOTH directions - and can expose an
# outage a monotonic-only check would pass.
$ck1 = @( (Row 1 0 1000 $devA 800), (Row 2 2000 2000 $devA 790), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )   # unix+2000 vs mono+1000 => skew exactly 1000 == tolerance
$v = Verdict $ck1 $T0 ($T0 + 2500)
if ($v.Status -eq 'pass') { Ok 'L7s-wall running FAST: skew exactly at the 1000 ms tolerance accepted' } else { Ko 'L7s-skew-edge' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
$ck2 = @( (Row 1 0 1000 $devA 800), (Row 2 2000 1999 $devA 790), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )   # skew 1001 > tolerance
$v = Verdict $ck2 $T0 ($T0 + 2500)
if ($v.Status -eq 'abort' -and ($v.Reasons -join ' ') -match 'wall and monotonic elapsed times disagree by 1001 ms') { Ok 'L7t-wall fast past tolerance (1001 ms) aborts' } else { Ko 'L7t-skew-over' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
$ck3 = @( (Row 1 0 1000 $devA 800), (Row 2 1000 3001 $devA 790), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )   # unix+1000 vs mono+2001 => skew 1001
$v = Verdict $ck3 $T0 ($T0 + 2500)
if ($v.Status -eq 'abort' -and ($v.Reasons -join ' ') -match 'disagree by 1001 ms') { Ok 'L7u-wall running SLOW past tolerance aborts (both directions fail closed)' } else { Ko 'L7u-skew-slow' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
# the outage-hiding case the old code passed: 60 s of real time with a tiny
# monotonic delta - gap-check green (mono only), last fresh, yet untrustworthy.
$ck4 = @( (Row 1 0 1000 $devA 800), (Row 2 60000 1050 $devA 790) )
$v = Get-Q4LadGpuVerdict -RawLines $ck4 -ExpectedDevices $devs -NowMs ($T0 + 60500) -WindowStartMs $T0
if ($v.Status -eq 'abort' -and ($v.Reasons -join ' ') -match 'disagree by 59950 ms') { Ok 'L7v-hidden outage (60 s wall vs 50 ms monotonic) now aborts; monotonic-gap-only could not see it' } else { Ko 'L7v-hidden' ("status=$($v.Status) :: " + ($v.Reasons -join ' / ')) }
if ((Get-Q4LadGpuVerdict -RawLines (GoodRows) -ExpectedDevices $devs -NowMs $NOW -WindowStartMs $T0 -ClockTolMs 50).Status -eq 'abort') { Ok 'L7w-absurd clock tolerance refused (would false-abort on ordinary NTP slew)' } else { Ko 'L7w-tolcfg' 'accepted' }

# ---------------------------------------------------------------------------
# L8: perfect plan = the REAL authenticated 0.0.0.0:8001 baseline + NAME attestation
$perfect = New-Q4LadderSafetyPlan -Ack 'NO_CLIENTS_MAINTENANCE_WINDOW' `
    -RestoreRecipe $realR -ActualRecipe $actualR -ApiKeyEnvVar 'QWEN4_API_KEY' `
    -ContextSteps $stepsOK -Layouts $layOK -ExpectedDevices $devs -RawLines (GoodRows) `
    -NowMs $NOW -WindowStartMs $T0
if (@($perfect.Refusals).Count -eq 0 -and $perfect.GpuVerdict.Status -eq 'pass' -and $perfect.GpuVerdict.ArmingAllowed) { Ok 'L8a-real-baseline plan: zero refusals, arming allowed' } else { Ko 'L8a-perfect' ("refusals=$(@($perfect.Refusals).Count) gpu=$($perfect.GpuVerdict.Status) :: " + ($perfect.Refusals -join ' / ')) }
$rt = $perfect.Retained
if ($rt -and $rt.RestoreRecipe.Bind -eq '0.0.0.0' -and $rt.RestoreRecipe.Port -eq 8001 -and $rt.RestoreRecipe.Ctx -eq 32768 -and $rt.ActualRecipe.Ctx -eq 65536 -and $rt.ApiKeyEnvVar -eq 'QWEN4_API_KEY' -and $rt.AuthAttested -and @($rt.LayoutPlan).Count -eq 3 -and @($rt.ContextLadder).Count -eq 4 -and @($rt.DevicePairs).Count -eq 2) {
    Ok 'L8b-validated RESTORE recipe WITH the wildcard bind 0.0.0.0 is retained, plus NAME-only attestation and the fixed layout plan'
} else { Ko 'L8b-retain' 'real baseline not retained correctly' }
if (-not ($perfect.PSObject.Properties.Name -contains 'AckBy') -and -not ($rt.PSObject.Properties.Name -contains 'AckBy') -and -not (@($rt.Keys) -contains 'AckBy')) { Ok 'L8c-no acknowledger-label field anywhere on the plan surface' } else { Ko 'L8c-label-surface' 'a label field survived' }
if ($perfect.ExecutionAllowed -eq $false -and @($perfect.ExecutionRefusal).Count -ge 3 -and (($perfect.ExecutionRefusal -join ' ') -match 'watchdog') -and (($perfect.ExecutionRefusal -join ' ') -match '0\.0\.0\.0:8001')) { Ok 'L8d-EVEN A PASSING PLAN refuses execution (watchdog/restoration not integrated - unconditional)' } else { Ko 'L8d-refuse' ("allowed=$($perfect.ExecutionAllowed)") }
if ((Test-Q4LadderExecutionEnabled).Enabled -eq $false) { Ok 'L8e-Test-Q4LadderExecutionEnabled is hard-coded false' } else { Ko 'L8e-enabled' 'claims enabled' }
$txt = (Format-Q4LadderSafetyPlan -Plan $perfect) -join "`n"
if ($txt -match 'EXECUTION: REFUSED' -and $txt -match 'bind=0\.0\.0\.0 port=8001 ctx=32768' -and $txt -match 'attested by credential NAME only: QWEN4_API_KEY' -and $txt -match 'acknowledger labels do not exist' -and $txt -match 'pending-layout-1' -and $txt -notmatch 'checks passed' -and -not ($txt.Contains($canary1) -or $txt.Contains($canary2))) {
    Ok 'L8f-printed plan shows the retained real baseline + NAME-only attestation, no labels, no canaries, never "checks passed"'
} else { Ko 'L8f-format' (($txt -split "`n" | Select-Object -First 4) -join ' / ') }
# every retained string is fixed/enum/pattern-locked (no free-form surface):
$retStrings = @( $rt.AckToken, $rt.ApiKeyEnvVar, $rt.RestoreRecipe.Layout, $rt.ActualRecipe.Layout, $rt.RestoreRecipe.KvK, $rt.ActualRecipe.KvV ) + @($rt.LayoutPlan | ForEach-Object { @($_.Name, $_.Role, $_.Status) })
$retBad = @($retStrings | Where-Object { (@($script:Q4LadAckToken) + $script:Q4LadCredEnvNames + $script:Q4LadChosenLayoutIds + $script:Q4LadLayoutPlanNames + $script:Q4LadKvTypes + @('default', 'additional', 'planned', 'pending')) -cnotcontains $_ })
if (-not @($retBad).Count) { Ok 'L8g-every retained text value equals a fixed enumerated constant (retention cannot carry a user-typed secret by construction)' } else { Ko 'L8g-enum' (@($retBad) -join ' | ') }
# loopback-only plan without any credential name is valid (no wildcard bind):
$loopplan = New-Q4LadderSafetyPlan -Ack 'NO_CLIENTS_MAINTENANCE_WINDOW' `
    -RestoreRecipe $loopR -ActualRecipe $actualR -ApiKeyEnvVar '' `
    -ContextSteps $stepsOK -Layouts $layOK -ExpectedDevices $devs -RawLines (GoodRows) `
    -NowMs $NOW -WindowStartMs $T0
if (@($loopplan.Refusals).Count -eq 0 -and $loopplan.Retained -and -not $loopplan.Retained.AuthAttested -and $null -eq $loopplan.Retained.ApiKeyEnvVar) { Ok 'L8h-loopback-only plan: no NAME attestation required, nothing claimed as authenticated' } else { Ko 'L8h-loopplan' (($loopplan.Refusals | Select-Object -First 2) -join ' / ') }

# ---------------------------------------------------------------------------
# L8i/j: non-loopback WITHOUT attestation refuses; target-miss semantics keep working
$unauth = New-Q4LadderSafetyPlan -Ack 'NO_CLIENTS_MAINTENANCE_WINDOW' `
    -RestoreRecipe $realR -ActualRecipe $actualR -ApiKeyEnvVar '' `
    -ContextSteps $stepsOK -Layouts $layOK -ExpectedDevices $devs -RawLines (GoodRows) `
    -NowMs $NOW -WindowStartMs $T0
$refTxt = ($unauth.Refusals -join ' ')
if (@($unauth.Refusals).Count -ge 1 -and $refTxt -match 'auth attestation missing' -and $refTxt -match 'NAME' -and $null -eq $unauth.Retained -and $unauth.ExecutionAllowed -eq $false) { Ok 'L8i-0.0.0.0 restore WITHOUT the credential NAME refuses (authenticated bind must be attested; name only, never a value)' } else { Ko 'L8i-unauth' ("refusals=$(@($unauth.Refusals).Count)") }
$tmRows = @( (Row 1 0 1000 $devA 450), (Row 2 800 1800 $devA 440), (Row 1 100 900 $devB 700), (Row 2 900 1700 $devB 695) )
$tm = New-Q4LadderSafetyPlan -Ack 'NO_CLIENTS_MAINTENANCE_WINDOW' `
    -RestoreRecipe $realR -ActualRecipe $actualR -ApiKeyEnvVar 'QWEN4_API_KEY' `
    -ContextSteps $stepsOK -Layouts $layOK -ExpectedDevices $devs -RawLines $tmRows `
    -NowMs $NOW -WindowStartMs $T0
$txtTm = (Format-Q4LadderSafetyPlan -Plan $tm) -join "`n"
if ($tm.GpuVerdict.Status -eq 'target-miss' -and -not $tm.GpuVerdict.ArmingAllowed -and
    (@($tm.Refusals) | Where-Object { $_ -match 'PRE-LAUNCH ARMING REFUSED' }).Count -and
    @($tm.Warnings).Count -ge 1 -and $txtTm -match 'WARNING' -and $txtTm -match 'arming: REFUSED' -and $txtTm -notmatch 'plan refusals: 0' -and $txtTm -notmatch 'checks passed') {
    Ok 'L8j-initial 400..511: arming REFUSED with prominent warning; the plan NEVER reads as all-checks-pass'
} else { Ko 'L8j-targetmiss' ("status=$($tm.GpuVerdict.Status) refusals=$(@($tm.Refusals).Count)") }
if ($tm.ExecutionAllowed -eq $false -and $tm.Retained -and $tm.Retained.RestoreRecipe.Bind -eq '0.0.0.0') { Ok 'L8k-target-miss plan still refuses execution AND retains the validated audit inputs' } else { Ko 'L8k-tm-retain' ("allowed=$($tm.ExecutionAllowed) retained=$($null -ne $tm.Retained)") }

# ---------------------------------------------------------------------------
# L8l: broken plan accumulates refusals and retains NOTHING
$broken = New-Q4LadderSafetyPlan -Ack 'BUSY' -RestoreRecipe $null -ActualRecipe $actualR -ApiKeyEnvVar 'LLAMA_API_KEY' `
    -ContextSteps @(262144, 196608) -Layouts $layOK -ExpectedDevices $devs -RawLines (GoodRows) `
    -NowMs $NOW -WindowStartMs $T0
$txtB = (Format-Q4LadderSafetyPlan -Plan $broken) -join "`n"
if (@($broken.Refusals).Count -ge 4 -and $null -eq $broken.Retained -and $txtB -match 'retained for audit: NOTHING' -and $broken.ExecutionAllowed -eq $false) { Ok 'L8l-bad plan: refusals accumulate, unvalidated inputs NOT retained, execution still refused' } else { Ko 'L8l-broken' ("refusals=$(@($broken.Refusals).Count) retained=$($null -ne $broken.Retained)") }

# ---------------------------------------------------------------------------
# L9: unknown args are conservative (binder + strict maps)
$threw = $false
try { New-Q4LadderSafetyPlan -NoSuchParameter 'x' } catch { $threw = $true }
if ($threw) { Ok 'L9a-unknown named parameter dies in the binder (no passthrough)' } else { Ko 'L9a-binder' 'accepted unknown parameter' }
$threw = $false
try { Get-Q4LadGpuVerdict 'a,b' 'c' 'd' } catch { $threw = $true }
if ($threw) { Ok 'L9b-positional calls die (PositionalBinding off - every input named)' } else { Ko 'L9b-pos' 'positional accepted' }
$threw = $false
try { Format-Q4LadderSafetyPlan $perfect } catch { $threw = $true }
if ($threw) { Ok 'L9c-Format-Q4LadderSafetyPlan refuses positional use (regression: the exact line the earlier Windows suite died on; all call sites use -Plan)' } else { Ko 'L9c-format' 'positional accepted' }

# ---------------------------------------------------------------------------
# L10: abort/recovery policy is honest about what is missing
$pol = Get-Q4LadAbortPolicy
$allowedStatus = @('NOT-INTEGRATED', 'UNPROVEN')
$badSt = @($pol.Items | Where-Object { $allowedStatus -notcontains $_.Status })
$allText = ($pol.Items | ForEach-Object { $_.Component + ' ' + $_.Detail }) -join ' '
if ($pol.Status -eq 'EXECUTION-REFUSED' -and -not $badSt.Count -and
    $allText -match 'Q4Launch' -and $allText -match 'Invoke-Q4VerifiedTeardown' -and
    $allText -match 'watchdog' -and $allText -match 'independently monitored' -and
    $allText -match '0\.0\.0\.0:8001' -and $allText -match 'never manages') {
    Ok 'L10a-policy names the job-object owner + token-verified teardown + independent watchdog + the REAL 0.0.0.0:8001 qwen4 restoration; production explicitly never managed; nothing claims done/safe'
} else { Ko 'L10a-policy' ("status=$($pol.Status) bad=$(@($badSt).Count)") }
if ($pol.Note -match 'never') { Ok 'L10b-policy note forbids reading checks as a safe run' } else { Ko 'L10b-note' $pol.Note }

# ---------------------------------------------------------------------------
# L11: bare-secret canaries across EVERY input surface -> zero retention, zero echo
$swept = New-Q4LadderSafetyPlan -Ack $canary1 `
    -RestoreRecipe ( @{ Bind = $canary1; Port = 8001; Ctx = 32768; Split = '50,50'; KvK = 'q8_0'; KvV = 'q8_0'; Layout = $canary2 } ) `
    -ActualRecipe ( @{ Bind = '127.0.0.1'; Port = 8001; Ctx = 65536; Split = $canary2; KvK = 'q8_0'; KvV = 'q8_0'; Layout = 'default' } ) `
    -ApiKeyEnvVar $canary2 `
    -ContextSteps $stepsOK `
    -Layouts @( @{ Name = $canary1; Role = 'default'; Status = 'planned' }, $layOK[1], $layOK[2] ) `
    -ExpectedDevices ( @(@{ Uuid = $canary2; Pci = $devA.Pci }, $devB) ) `
    -RawLines ( @( (Row 1 0 1000 $devA 800), (Row 2 800 1800 $devA 790) ) + "9,$T0,2000,$canary1,$($devB.Pci),700,ok" ) `
    -NowMs $NOW -WindowStartMs $T0
$txt3 = ((Format-Q4LadderSafetyPlan -Plan $swept) -join "`n") + "`n" + ($swept.Refusals -join "`n") + "`n" + ($swept.Warnings -join "`n")
if (@($swept.Refusals).Count -ge 6 -and $null -eq $swept.Retained -and -not $txt3.Contains($canary1) -and -not $txt3.Contains($canary2)) {
    Ok 'L11a-canary sweep across ack/bind/layout/env/split/name/device/sample rows: every surface refuses, nothing retained, NO canary anywhere in output'
} else { Ko 'L11a-sweep' ("refusals=$(@($swept.Refusals).Count) retained=$($null -ne $swept.Retained) leak1=$($txt3.Contains($canary1)) leak2=$($txt3.Contains($canary2))") }
if ($perfect.Retained.ApiKeyEnvVar -cnotmatch '=' -and $perfect.Retained.ApiKeyEnvVar -cin $script:Q4LadCredEnvNames) { Ok 'L11b-retained credential field is the fixed enumerated NAME - no field can carry a value or a label' } else { Ko 'L11b-surface' 'unexpected retained env field' }
$txtReal = (Format-Q4LadderSafetyPlan -Plan $perfect) -join "`n"
if ($txtReal -match 'NAME only' -and -not ($txtReal -match 'AK=|key=[^ ]|token=')) { Ok 'L11c-real-baseline output proves auth by NAME only; no secret-shaped text anywhere' } else { Ko 'L11c-attest' 'secret-shaped text in output' }

# ---------------------------------------------------------------------------
# L12: source audit - the checks-only promise, mechanically
$src = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'ladder-safety.ps1') -Raw
$forbidden = @('Start-Process', 'nvidia-smi', 'Get-CimInstance', 'Get-NetTCPConnection', 'Invoke-WebRequest',
               'Invoke-Expression', 'Add-Type', 'New-Item', 'Set-Content', 'Remove-Item', 'Start-Job',
               'Get-Date', 'Start-Sleep', 'Register-ObjectEvent', 'System.Threading.Mutex')
$hits = @($forbidden | Where-Object { $src -match [regex]::Escape($_) })
if (-not $hits.Count) { Ok 'L12a-module contains no host-touching calls (checks-only by construction, no hidden watchdog pretence)' } else { Ko 'L12a-audit' ($hits -join ', ') }
if ($src -notmatch '(?m)^\s*exit\s') { Ok 'L12b-module never calls exit (a dot-sourced library cannot kill the caller by accident)' } else { Ko 'L12b-exit' 'top-level exit found' }

# ---------------------------------------------------------------------------
Write-Host ("`n{0} passed, {1} failed, {2} skipped" -f $pass, $fail, $skip) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
if ($fail) { exit 1 } else { exit 0 }
